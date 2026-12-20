import AppKit
import Observation
import SwiftUI

// MARK: - Metrics

/// Layout and surface constants for the floating Glass Circle form of the Glass Pill.
/// Every number comes from the pill scale (34 · 21 · 13 · 8 · 5) or shared `GlassPillMetrics`.
enum GlassCircleMetrics {
    static let diameter: CGFloat = GlassPillMetrics.height              // 34
    static let radius: CGFloat = GlassPillMetrics.cornerRadius          // 17
    static let wellDiameter: CGFloat = GlassPillMetrics.disc            // 21
    static let wellRadius: CGFloat = GlassPillMetrics.disc / 2          // 10.5
    static let wellInset: CGFloat = GlassPillMetrics.inset              // 6.5
    static let markInk: CGFloat = GlassPillProcessingMark.inkSize       // 13
    static let trackRadius: CGFloat = 13.75
    static let tickCount: Int = 18
    static let tickWidth: CGFloat = GlassPillMetrics.barWidth           // 2
    static let tickMinLength: CGFloat = GlassPillMetrics.barRest        // 2
    static let tickMaxLength: CGFloat = GlassPillMenuGeometry.padding   // 5
    static let hitRadius: CGFloat = 20
    static let edgeInset: CGFloat = 21
    static let dropGap: CGFloat = GlassPillMenuGeometry.gap             // 13
    static let dropOverhang: CGFloat = GlassPillMenuGeometry.overhang   // 13
    static let dropCornerRadius: CGFloat = GlassPillMenuGeometry.cornerRadius // 13
    static let pointerProximity: CGFloat = 89

    /// The ink ring that leaves the well when a memory whisper is absorbed:
    /// from the well's edge (10.5) to the rim (17) as it fades.
    static let whisperRippleDuration: Double = 0.42
    static let whisperRippleAlpha: Double = 0.35
    static let whisperRippleLineWidth: CGFloat = 1.5

    static let panelSize = CGSize(
        width: diameter + 2 * GlassPillGooShape.Margins.circle.side,   // 578
        height: diameter + GlassPillGooShape.Margins.circle.top + GlassPillGooShape.Margins.circle.bottom // 442
    )
    static let circleCenterInPanel = CGPoint(x: panelSize.width / 2, y: panelSize.height / 2) // (289, 221)
    static let circleFrameInPanel = CGRect(
        x: GlassPillGooShape.Margins.circle.side,                       // 272
        y: GlassPillGooShape.Margins.circle.top,                        // 204
        width: diameter,
        height: diameter
    )

    static let rootMenuSize = CGSize(width: GlassPillMenuGeometry.width, height: 88)
    static let fullMenuHairlineHeight: CGFloat = 9
    static let fullMenuSize = CGSize(width: GlassPillMenuGeometry.width, height: 123)
    static let meetingMenuHeaderHeight: CGFloat = 54
    static let meetingMenuHairlineHeight: CGFloat = 5
    static let meetingMenuSize = CGSize(width: GlassPillMenuGeometry.width, height: 93)
}

// MARK: - Drop Placement & Coordinates

enum GlassCircleDisplayTarget {
    /// Resolves the target display ID for Glass Circle:
    /// 1. Connected `pinnedDisplayId` (Settings → Indicator → Display) always wins.
    /// 2. Connected `storedDisplayId` (last dragged display) when unpinned.
    /// 3. `fallbackDisplayID` (active/pointer/main screen).
    static func resolve(
        availableDisplayIDs: [Int],
        pinnedDisplayId: Int?,
        storedDisplayId: Int?,
        fallbackDisplayID: Int?
    ) -> Int? {
        if let pinnedDisplayId, availableDisplayIDs.contains(pinnedDisplayId) {
            return pinnedDisplayId
        }
        if let storedDisplayId, availableDisplayIDs.contains(storedDisplayId) {
            return storedDisplayId
        }
        return fallbackDisplayID ?? availableDisplayIDs.first
    }
}

/// Quadrant-aware drop layout: grows upward in the lower half of the screen,
/// downward in the upper half, leans toward horizontal center, and always keeps
/// every drop inside both `visibleFrame` and the hosting panel bounds.
enum GlassCircleDropLayout {
    enum Lean: String, Equatable, Sendable {
        case leading
        case trailing

        var mirroredRows: Bool { self == .trailing }
    }

    static let screenEdgePadding: CGFloat = 8

    static func edge(circleCenter: CGPoint, visibleFrame: CGRect) -> GlassPillGooShape.DropEdge {
        // AppKit screen Y increases upward; tie at midY rises (.above).
        circleCenter.y <= visibleFrame.midY ? .above : .below
    }

    static func resolvedEdge(
        preferred: GlassPillGooShape.DropEdge,
        menuHeight: CGFloat,
        circleFrameOnScreen: CGRect,
        visibleFrame: CGRect
    ) -> GlassPillGooShape.DropEdge {
        let needed = GlassCircleMetrics.dropGap + menuHeight + screenEdgePadding
        let spaceAbove = visibleFrame.maxY - circleFrameOnScreen.maxY
        let spaceBelow = circleFrameOnScreen.minY - visibleFrame.minY
        if preferred == .above, spaceAbove < needed, spaceBelow > spaceAbove {
            return .below
        }
        if preferred == .below, spaceBelow < needed, spaceAbove > spaceBelow {
            return .above
        }
        return preferred
    }

    static func lean(circleCenter: CGPoint, visibleFrame: CGRect) -> Lean {
        circleCenter.x <= visibleFrame.midX ? .leading : .trailing
    }

    /// Computes a rising-space `GlassPillMenuPlacement` relative to the circle's 34 × 34 frame.
    static func placement(
        menuSize: CGSize,
        centred: Bool,
        lean: Lean,
        circleFrameOnScreen: CGRect,
        visibleFrame: CGRect
    ) -> GlassPillMenuPlacement {
        let d = GlassCircleMetrics.diameter
        let overhang = GlassCircleMetrics.dropOverhang
        let gap = GlassCircleMetrics.dropGap
        let maxAllowedWidth = max(d, visibleFrame.width - 2 * screenEdgePadding)
        let w = min(menuSize.width, maxAllowedWidth)
        let h = menuSize.height

        var x: CGFloat
        if centred {
            let x0 = (d - w) / 2
            let neckLo = d + overhang - w
            let neckHi = -overhang
            x = (neckLo <= neckHi) ? min(max(x0, neckLo), neckHi) : x0
        } else {
            x = lean == .leading ? -overhang : (d + overhang - w)
        }

        // Hard horizontal screen clamp so drops never hide off left or right screen edges.
        let screenLo = visibleFrame.minX + screenEdgePadding - circleFrameOnScreen.minX
        let screenHi = visibleFrame.maxX - screenEdgePadding - w - circleFrameOnScreen.minX
        if screenLo <= screenHi {
            x = min(max(x, screenLo), screenHi)
        } else {
            x = (visibleFrame.midX - w / 2) - circleFrameOnScreen.minX
        }

        // Hard panel safety clamp so drops never clip inside the transparent circle panel.
        let panelSide = GlassPillGooShape.Margins.circle.side
        let panelLo = -(panelSide - screenEdgePadding)
        let panelHi = d + (panelSide - screenEdgePadding) - w
        if panelLo <= panelHi {
            x = min(max(x, panelLo), panelHi)
        }

        let anchor = CGRect(
            x: GlassCircleMetrics.wellInset,
            y: GlassCircleMetrics.wellInset,
            width: GlassCircleMetrics.wellDiameter,
            height: GlassCircleMetrics.wellDiameter
        )
        let target = CGRect(x: x, y: -(gap + h), width: w, height: h)
        return GlassPillMenuPlacement(anchor: anchor, target: target)
    }

    /// Converts a rising-space target rect (relative to the 34 × 34 circle frame)
    /// into the top-left panel coordinate system, mirroring about y = 17 for `.below`.
    static func panelTopLeftRect(
        forRisingTarget target: CGRect,
        edge: GlassPillGooShape.DropEdge
    ) -> CGRect {
        let localRect: CGRect = if edge == .below {
            CGRect(
                x: target.minX,
                y: GlassCircleMetrics.diameter - target.maxY,
                width: target.width,
                height: target.height
            )
        } else {
            target
        }
        return localRect.offsetBy(
            dx: GlassCircleMetrics.circleFrameInPanel.minX,
            dy: GlassCircleMetrics.circleFrameInPanel.minY
        )
    }

    /// Screen rect in AppKit bottom-left coordinates corresponding to `target`.
    static func screenRect(
        forRisingTarget target: CGRect,
        edge: GlassPillGooShape.DropEdge,
        panelOrigin: CGPoint
    ) -> CGRect {
        let topLeft = panelTopLeftRect(forRisingTarget: target, edge: edge)
        return CGRect(
            x: panelOrigin.x + topLeft.minX,
            y: panelOrigin.y + (GlassCircleMetrics.panelSize.height - topLeft.maxY),
            width: topLeft.width,
            height: topLeft.height
        )
    }
}

// MARK: - Pointer Regions & Fly-Through Guard

/// Hit-testing and keep-open funnel regions in top-left 490 × 362 panel coordinates.
enum GlassCirclePointerRegions {
    static let neckAbove = CGRect(
        x: GlassCircleMetrics.circleFrameInPanel.minX,
        y: GlassCircleMetrics.circleFrameInPanel.minY - GlassCircleMetrics.dropGap,
        width: GlassCircleMetrics.diameter,
        height: GlassCircleMetrics.dropGap
    )
    static let neckBelow = CGRect(
        x: GlassCircleMetrics.circleFrameInPanel.minX,
        y: GlassCircleMetrics.circleFrameInPanel.maxY,
        width: GlassCircleMetrics.diameter,
        height: GlassCircleMetrics.dropGap
    )

    static func discContains(_ pointInPanelTopLeft: CGPoint) -> Bool {
        let dx = pointInPanelTopLeft.x - GlassCircleMetrics.circleCenterInPanel.x
        let dy = pointInPanelTopLeft.y - GlassCircleMetrics.circleCenterInPanel.y
        return hypot(dx, dy) <= GlassCircleMetrics.hitRadius
    }

    /// Region that captures pointer events (panel `ignoresMouseEvents = false`):
    /// the disc (radius 20), the resting drop rect, and the 34 × 13 neck between them.
    static func interactiveContains(
        pointInPanelTopLeft: CGPoint,
        dropRectInPanelTopLeft: CGRect?,
        edge: GlassPillGooShape.DropEdge
    ) -> Bool {
        if discContains(pointInPanelTopLeft) {
            return true
        }
        guard let dropRect = dropRectInPanelTopLeft, !dropRect.isEmpty else {
            return false
        }
        if dropRect.contains(pointInPanelTopLeft) {
            return true
        }
        let neck = edge == .below ? neckBelow : neckAbove
        return neck.contains(pointInPanelTopLeft)
    }

    /// Region that keeps an already-open menu open: `interactiveContains` plus
    /// the convex hull connecting the disc circle and the drop rect.
    static func keepOpenContains(
        pointInPanelTopLeft: CGPoint,
        dropRectInPanelTopLeft: CGRect?,
        edge: GlassPillGooShape.DropEdge
    ) -> Bool {
        if interactiveContains(
            pointInPanelTopLeft: pointInPanelTopLeft,
            dropRectInPanelTopLeft: dropRectInPanelTopLeft,
            edge: edge
        ) {
            return true
        }
        guard let dropRect = dropRectInPanelTopLeft, !dropRect.isEmpty else {
            return false
        }
        var samplePoints: [CGPoint] = []
        let discSteps = 16
        for i in 0..<discSteps {
            let a = Double(i) / Double(discSteps) * 2 * .pi
            samplePoints.append(CGPoint(
                x: GlassCircleMetrics.circleCenterInPanel.x + GlassCircleMetrics.hitRadius * CGFloat(cos(a)),
                y: GlassCircleMetrics.circleCenterInPanel.y + GlassCircleMetrics.hitRadius * CGFloat(sin(a))
            ))
        }
        samplePoints.append(CGPoint(x: dropRect.minX, y: dropRect.minY))
        samplePoints.append(CGPoint(x: dropRect.maxX, y: dropRect.minY))
        samplePoints.append(CGPoint(x: dropRect.maxX, y: dropRect.maxY))
        samplePoints.append(CGPoint(x: dropRect.minX, y: dropRect.maxY))

        let hull = convexHull(of: samplePoints)
        return polygonContains(hull, point: pointInPanelTopLeft)
    }

    static func convexHull(of points: [CGPoint]) -> [CGPoint] {
        guard points.count >= 3 else { return points }
        let sorted = points.sorted { lhs, rhs in
            lhs.x != rhs.x ? lhs.x < rhs.x : lhs.y < rhs.y
        }
        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        var lower: [CGPoint] = []
        for p in sorted {
            while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 {
                lower.removeLast()
            }
            lower.append(p)
        }
        var upper: [CGPoint] = []
        for p in sorted.reversed() {
            while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 {
                upper.removeLast()
            }
            upper.append(p)
        }
        lower.removeLast()
        upper.removeLast()
        return lower + upper
    }

    static func polygonContains(_ polygon: [CGPoint], point: CGPoint) -> Bool {
        guard polygon.count >= 3 else { return false }
        var hasPos = false
        var hasNeg = false
        for i in 0..<polygon.count {
            let a = polygon[i]
            let b = polygon[(i + 1) % polygon.count]
            let cross = (b.x - a.x) * (point.y - a.y) - (b.y - a.y) * (point.x - a.x)
            if cross > 1e-6 { hasPos = true }
            if cross < -1e-6 { hasNeg = true }
            if hasPos && hasNeg { return false }
        }
        return true
    }
}

/// Prevents the drop from opening when a fast pointer sweeps over the floating circle.
struct GlassCircleFlyThroughGuard: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case none
        case openNow
        case scheduleOpen(after: TimeInterval)
        case cancelPending
    }

    struct Sample: Equatable, Sendable {
        var point: CGPoint
        var time: TimeInterval
    }

    static let speedThreshold: CGFloat = 1400
    static let dwellDelay: TimeInterval = 0.070

    private(set) var lastSample: Sample?
    private(set) var wasInDisc = false
    private(set) var pendingOpen = false

    mutating func reset() {
        lastSample = nil
        wasInDisc = false
        pendingOpen = false
    }

    mutating func evaluate(
        inDisc: Bool,
        screenPoint: CGPoint,
        timestamp: TimeInterval,
        anyMouseButtonDown: Bool
    ) -> Action {
        let speed: CGFloat = if let lastSample, timestamp > lastSample.time {
            hypot(screenPoint.x - lastSample.point.x, screenPoint.y - lastSample.point.y)
                / CGFloat(timestamp - lastSample.time)
        } else {
            0
        }
        lastSample = Sample(point: screenPoint, time: timestamp)

        guard inDisc else {
            let shouldCancel = pendingOpen
            wasInDisc = false
            pendingOpen = false
            return shouldCancel ? .cancelPending : .none
        }
        guard !anyMouseButtonDown else {
            let shouldCancel = pendingOpen
            wasInDisc = true
            pendingOpen = false
            return shouldCancel ? .cancelPending : .none
        }

        if !wasInDisc {
            wasInDisc = true
            if speed < Self.speedThreshold {
                pendingOpen = false
                return .openNow
            } else {
                pendingOpen = true
                return .scheduleOpen(after: Self.dwellDelay)
            }
        }
        return .none
    }
}

// MARK: - 18-Tick Voice Ring

/// Circular 18-tick voice meter sitting on the 13.75 pt track around the 21 pt well.
struct GlassCircleVoiceRingModel: Equatable, Sendable {
    static let tickCount = GlassCircleMetrics.tickCount
    static let trackRadius = GlassCircleMetrics.trackRadius
    static let tickWidth = GlassCircleMetrics.tickWidth
    static let minLength = GlassCircleMetrics.tickMinLength
    static let maxLength = GlassCircleMetrics.tickMaxLength
    static let travel: TimeInterval = GlassPillWaveformModel.travel
    static let meetingSilenceSleepThreshold: TimeInterval = 2.0

    private struct HistorySample: Equatable, Sendable {
        let time: TimeInterval
        let level: Double
    }

    private(set) var lengths = [CGFloat](repeating: minLength, count: tickCount)
    private(set) var tintAmounts = [Double](repeating: 0, count: tickCount)
    private var lastTime: TimeInterval?
    private var silentSince: TimeInterval?
    private var history: [HistorySample] = []
    private(set) var isSleepingInMeetingSilence = false

    var isAtRest: Bool {
        lastTime == nil && silentSince == nil && history.isEmpty && !isSleepingInMeetingSilence
    }

    static func angle(for index: Int) -> Double {
        -Double.pi / 2 + Double(index) * (2 * Double.pi / Double(tickCount))
    }

    /// Every 3rd tick aligns with one of the 6 Resonant mark dots and reaches full height.
    static func baseWeight(for index: Int) -> Double {
        index % 3 == 0 ? 1.0 : 0.72
    }

    static func stepDistanceFromTop(for index: Int) -> Int {
        let wrapped = ((index % tickCount) + tickCount) % tickCount
        return min(wrapped, tickCount - wrapped)
    }

    static func liveTargetLength(index: Int, level: Double, time: TimeInterval, steady: Bool) -> CGFloat {
        let base = baseWeight(for: index)
        let texture: Double
        if steady {
            texture = 0.78
        } else {
            let weight = GlassPillWaveformModel.character(index)
            let pace = 6 + 7 * GlassPillWaveformModel.character(index, salt: 1)
            let phase = 2 * .pi * GlassPillWaveformModel.character(index, salt: 2)
            let syllable = 0.5 + 0.5 * sin(time * pace + phase) * sin(time * (1.7 + 1.3 * weight) + Double(index) * 0.9)
            texture = 0.14 + 0.86 * (0.45 * weight + 0.55 * syllable)
        }
        let reach = min(max(level * base * texture * 1.35, 0), 1)
        return minLength + (maxLength - minLength) * CGFloat(reach)
    }

    static func reachRatio(for length: CGFloat) -> Double {
        Double(min(max((length - minLength) / max(maxLength - minLength, 0.001), 0), 1))
    }

    mutating func reset(toSilent: Bool = true) {
        if toSilent {
            lengths = [CGFloat](repeating: Self.minLength, count: Self.tickCount)
            tintAmounts = [Double](repeating: 0, count: Self.tickCount)
        }
        history.removeAll()
        lastTime = nil
        silentSince = nil
        isSleepingInMeetingSilence = false
    }

    mutating func step(level: Double, time: TimeInterval, steady: Bool, isMeeting: Bool = false) {
        let dt = min(max(time - (lastTime ?? time), 0), 0.05)
        lastTime = time
        let clampedLevel = min(max(level, 0), 1)

        if isMeeting {
            if clampedLevel <= 0.015 {
                let start = silentSince ?? time
                silentSince = start
                if time - start >= Self.meetingSilenceSleepThreshold {
                    isSleepingInMeetingSilence = true
                }
            } else {
                silentSince = nil
                isSleepingInMeetingSilence = false
            }
        } else {
            silentSince = nil
            isSleepingInMeetingSilence = false
        }

        history.append(HistorySample(time: time, level: clampedLevel))
        let horizon = Double(Self.tickCount / 2 + 1) * Self.travel
        if let keepIndex = history.firstIndex(where: { $0.time >= time - horizon }), keepIndex > 1 {
            history.removeFirst(keepIndex - 1)
        }

        let attack = CGFloat(1 - pow(1 - 0.5, dt * 60))
        let release = CGFloat(1 - pow(1 - 0.16, dt * 60))

        for index in 0..<Self.tickCount {
            let voice = steady ? clampedLevel : heardLevel(index: index, at: time)
            let target = Self.liveTargetLength(index: index, level: voice, time: time, steady: steady)
            let current = lengths[index]
            let next = current + (target - current) * (target > current ? attack : release)
            lengths[index] = next
            let scaledHeight = GlassPillMetrics.barRest
                + CGFloat(Self.reachRatio(for: next)) * (GlassPillMetrics.barMax - GlassPillMetrics.barRest)
            tintAmounts[index] = GlassPillWaveformModel.tint(height: scaledHeight)
        }
    }

    private func heardLevel(index: Int, at time: TimeInterval) -> Double {
        let steps = Self.stepDistanceFromTop(for: index)
        let when = time - Double(steps) * Self.travel
        return history.last(where: { $0.time <= when + 1e-9 })?.level ?? history.first?.level ?? 0
    }

    /// Nearest of the 6 logo dots for tick `index` (`0..<18`) when ticks collapse inward.
    static func targetDotIndex(forTick index: Int) -> Int {
        ((index + 1) / 3) % 6
    }

    static func dotAngle(forDotIndex k: Int) -> Double {
        -Double.pi / 2 + Double(k) * (2 * Double.pi / 6)
    }

    static func collapsedGeometry(
        index: Int,
        length: CGFloat,
        collapse: Double
    ) -> (center: CGPoint, angle: Double, length: CGFloat, opacity: Double) {
        let p = min(max(collapse, 0), 1)
        let eased = p * p * (3 - 2 * p)
        let startAngle = angle(for: index)
        let targetAngle = dotAngle(forDotIndex: targetDotIndex(forTick: index))
        // Shortest angular delta
        var delta = targetAngle - startAngle
        while delta > .pi { delta -= 2 * .pi }
        while delta < -.pi { delta += 2 * .pi }
        let angleNow = startAngle + delta * eased
        let startRadius = trackRadius
        let targetRadius = GlassPillProcessingMark.rings[1].radius * GlassPillProcessingMark.scale // 5.02
        let r = startRadius + (targetRadius - startRadius) * CGFloat(eased)
        let l = length + (Self.tickWidth - length) * CGFloat(eased)
        return (
            center: CGPoint(x: cos(angleNow) * Double(r), y: sin(angleNow) * Double(r)),
            angle: angleNow,
            length: l,
            opacity: max(0, 1 - eased)
        )
    }
}

// MARK: - Swirl Math & Lifecycle Engine

/// Pure deterministic swirl mathematics for the meeting lifecycle & dictation transitions.
/// Centroid of the 6-dot ring stays at `(0, 0)` across all states because every ring
/// shares one `r(t)` and one base phase `theta(t)` across `2πk/6` offsets.
enum GlassCircleSwirlEngine {
    static let r1: Double = Double(GlassPillProcessingMark.rings[1].radius * GlassPillProcessingMark.scale) // ~5.02
    static let rho1: Double = Double(GlassPillProcessingMark.rings[1].dot * GlassPillProcessingMark.scale)   // ~1.48
    static let rho0: Double = Double(GlassPillProcessingMark.rings[0].dot * GlassPillProcessingMark.scale)   // ~2.26
    static let rhoRec: Double = 4.0 // 8 pt diameter crimson record dot
    static let rTrack: Double = Double(GlassCircleMetrics.trackRadius)                                       // 13.75
    static let wellRadius: Double = Double(GlassCircleMetrics.wellRadius)                                    // 10.5
    static let outerRadius: Double = Double(GlassCircleMetrics.radius)                                       // 17.0

    static let startingOmega: Double = 2 * .pi / 1.6
    static let startingTau: Double = 0.25
    static let startingSkipThreshold: Double = 0.180

    static let ignitionInfallDuration: Double = 0.520
    static let ignitionDotsHideAt: Double = 0.442
    static let ignitionRibbonDuration: Double = 0.760
    static let ignitionCollapseStart: Double = 0.760
    static let ignitionCollapseDuration: Double = 0.220
    static let ignitionCoreCrimsonAt: Double = 0.416
    static let ignitionCoreSwellAt: Double = 0.442
    static let ignitionCoreKickAt: Double = 0.940
    static let ignitionTickBloomStart: Double = 0.860
    static let ignitionTickStep: Double = 0.012
    static let ignitionTickDuration: Double = 0.060
    static let ignitionBannerAt: Double = 0.560
    static let ignitionTotalDuration: Double = 1.100

    static let wrapUpTicksDuration: Double = 0.160
    static let wrapUpCoreShrinkDuration: Double = 0.200
    static let wrapUpUnspoolStart: Double = 0.160
    static let wrapUpUnspoolDuration: Double = 0.440
    static let wrapUpDotsOutStart: Double = 0.120
    static let wrapUpDotsOutDuration: Double = 0.260
    static let wrapUpCoreInkStart: Double = 0.200
    static let wrapUpCoreInkDuration: Double = 0.220

    struct DotPoint: Equatable, Sendable {
        let center: CGPoint
        let radius: CGFloat
        let opacity: Double
        let crimsonMix: Double
    }

    struct GhostRing: Equatable, Sendable {
        let alphaMultiplier: Double
        let dots: [DotPoint]
    }

    struct RibbonArc: Equatable, Sendable {
        let radius: Double
        let headAngle: Double
        let length: Double
        let lineWidth: CGFloat
        let tailAlpha: Double
        let headAlpha: Double
        let headBloomRadius: CGFloat
    }

    struct RippleRing: Equatable, Sendable {
        let radius: Double
        let lineWidth: CGFloat
        let alpha: Double
        let isEmerald: Bool
    }

    static func phi(_ k: Int) -> Double {
        -Double.pi / 2 + Double(k) * (Double.pi / 3)
    }

    static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        guard edge1 > edge0 else { return x >= edge1 ? 1 : 0 }
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// Starting orbit angle and angular velocity at `elapsed` seconds:
    /// `Theta_s(t) = omega_s * (t - tau * (1 - e^{-t/tau}))`.
    static func startingOrbit(elapsed: Double) -> (angle: Double, angularVelocity: Double) {
        let t = max(0, elapsed)
        let expFactor = exp(-t / startingTau)
        let angle = startingOmega * (t - startingTau * (1 - expFactor))
        let velocity = startingOmega * (1 - expFactor)
        return (angle, velocity)
    }

    static func startingDotPoints(elapsed: Double) -> [DotPoint] {
        let (theta, _) = startingOrbit(elapsed: elapsed)
        return (0..<6).map { k in
            let a = phi(k) + theta
            return DotPoint(
                center: CGPoint(x: cos(a) * r1, y: sin(a) * r1),
                radius: CGFloat(rho1),
                opacity: GlassPillProcessingMark.rings[1].opacity,
                crimsonMix: 0
            )
        }
    }

    static func startingCenterOpacity(elapsed: Double, reduceMotion: Bool) -> Double {
        reduceMotion ? 0.78 : (0.55 + 0.45 * abs(sin(max(0, elapsed) * 3.0)))
    }

    /// Evaluates ignition infall parameters at normalized `u = t / 0.520` (`0...1`).
    /// Guarantee: `Θ'(0) = omega0`, `r(1) = 0`.
    static func ignitionInfallParams(
        u: Double,
        theta0: Double,
        omega0: Double
    ) -> (theta: Double, radius: Double, dotRadius: Double, crimsonMix: Double) {
        let uc = min(max(u, 0), 1)
        let E = uc * uc * uc
        let kLinear = omega0 * ignitionInfallDuration
        let totalSweep = 7 * Double.pi / 4
        let theta = theta0 + kLinear * uc + (totalSweep - kLinear) * E
        let radius = r1 * (1 - E)
        let dotRadius = rho1 * (1 - 0.45 * E)
        let crimsonMix = min(max((E - 0.4) / 0.6, 0), 1)
        return (theta, radius, dotRadius, crimsonMix)
    }

    static func ignitionDotRings(
        elapsed: Double,
        theta0: Double,
        omega0: Double
    ) -> (primary: [DotPoint], ghosts: [GhostRing]) {
        guard elapsed >= 0, elapsed < ignitionDotsHideAt else {
            return ([], [])
        }
        let u = min(max(elapsed / ignitionInfallDuration, 0), 1)
        let p = ignitionInfallParams(u: u, theta0: theta0, omega0: omega0)
        let primary = (0..<6).map { k in
            let a = phi(k) + p.theta
            return DotPoint(
                center: CGPoint(x: cos(a) * p.radius, y: sin(a) * p.radius),
                radius: CGFloat(p.dotRadius),
                opacity: GlassPillProcessingMark.rings[1].opacity,
                crimsonMix: p.crimsonMix
            )
        }
        let ghostAlphas = [0.5, 0.3, 0.16, 0.07]
        var ghosts: [GhostRing] = []
        for (jIndex, alphaMult) in ghostAlphas.enumerated() {
            let ug = u - 0.035 * Double(jIndex + 1)
            guard ug > 0 else { continue }
            let gp = ignitionInfallParams(u: ug, theta0: theta0, omega0: omega0)
            let gDots = (0..<6).map { k in
                let a = phi(k) + gp.theta
                return DotPoint(
                    center: CGPoint(x: cos(a) * gp.radius, y: sin(a) * gp.radius),
                    radius: CGFloat(gp.dotRadius),
                    opacity: GlassPillProcessingMark.rings[1].opacity * alphaMult,
                    crimsonMix: gp.crimsonMix
                )
            }
            ghosts.append(GhostRing(alphaMultiplier: alphaMult, dots: gDots))
        }
        return (primary, ghosts)
    }

    static func ignitionRibbon(elapsed: Double) -> RibbonArc? {
        guard elapsed >= 0, elapsed <= ignitionRibbonDuration else { return nil }
        let v = min(max(elapsed / ignitionRibbonDuration, 0), 1)
        let D = 1 - pow(1 - v, 3)
        let head = -Double.pi / 2 + 3 * Double.pi * D // +540° * D
        let length = 2 * Double.pi * (0.12 + 0.88 * smoothstep(0.35, 1.0, v))
        return RibbonArc(
            radius: rTrack,
            headAngle: head,
            length: length,
            lineWidth: 2,
            tailAlpha: 0,
            headAlpha: 0.95,
            headBloomRadius: 2
        )
    }

    static func ignitionCollapseRing(elapsed: Double) -> RibbonArc? {
        guard elapsed > ignitionCollapseStart,
              elapsed <= ignitionCollapseStart + ignitionCollapseDuration else { return nil }
        let w = min(max((elapsed - ignitionCollapseStart) / ignitionCollapseDuration, 0), 1)
        let r = rTrack + (rhoRec - rTrack) * (w * w * w)
        let width = CGFloat(2 - w)
        let alpha = 0.9 * (1 - w * w)
        return RibbonArc(
            radius: r,
            headAngle: -Double.pi / 2,
            length: 2 * Double.pi,
            lineWidth: width,
            tailAlpha: alpha,
            headAlpha: alpha,
            headBloomRadius: 0
        )
    }

    /// Evaluates a unit step spring (`0 -> 1`) deterministically for pure swirl timing.
    static func springUnitStep(elapsed: Double, response: Double, damping: Double) -> Double {
        guard elapsed > 0 else { return 0 }
        var spring = GlassPillSpring(value: 0, velocity: 0)
        spring.step(toward: 1, GlassPillSpring.Tuning(response: response, damping: damping), dt: min(elapsed, 2.0))
        return spring.value
    }

    /// Evaluates a unit impulse decay (`0 -> peak -> 0`) via velocity kick for the collapse core kick.
    static func springKick(elapsed: Double, response: Double = 0.22, damping: Double = 0.70) -> Double {
        guard elapsed > 0, elapsed < 1.2 else { return 0 }
        var spring = GlassPillSpring(value: 0, velocity: 1.0 / max(response * 0.28, 0.01))
        spring.step(toward: 0, GlassPillSpring.Tuning(response: response, damping: damping), dt: elapsed)
        return max(-0.2, min(0.35, spring.value))
    }

    static func ignitionCoreState(
        elapsed: Double,
        startedFromStarting: Bool
    ) -> (radius: CGFloat, crimsonMix: Double, glowOpacity: Double) {
        let swellT = max(0, elapsed - ignitionCoreSwellAt)
        let swellProgress = springUnitStep(elapsed: swellT, response: 0.34, damping: 0.62)
        let kickT = max(0, elapsed - ignitionCoreKickAt)
        let kickScale = 1 + 0.12 * springKick(elapsed: kickT, response: 0.22, damping: 0.70)
        let r = (rho0 + (rhoRec - rho0) * swellProgress) * max(0.85, kickScale)
        let crimsonMix: Double = if startedFromStarting {
            1.0
        } else {
            min(max((elapsed - ignitionCoreCrimsonAt) / 0.12, 0), 1)
        }
        let glowProgress = min(max((elapsed - ignitionCoreCrimsonAt) / 0.20, 0), 1)
        return (CGFloat(r), crimsonMix, glowProgress)
    }

    static func ignitionTickReveal(index: Int, elapsed: Double) -> Double {
        let start = ignitionTickBloomStart + Double(index) * ignitionTickStep
        guard elapsed >= start else { return 0 }
        return smoothstep(0, ignitionTickDuration, elapsed - start)
    }

    static func wrapUpTickVisibility(index: Int, elapsed: Double) -> Double {
        guard elapsed < wrapUpTicksDuration else { return 0 }
        // Anticlockwise vanish: 17 down to 0, 8 ms apart, collapsing into dots by 160 ms
        let order = (GlassCircleVoiceRingModel.tickCount - index) % GlassCircleVoiceRingModel.tickCount
        let start = Double(order) * 0.008
        let fade = 1 - smoothstep(start, start + 0.030, elapsed)
        return max(0, fade)
    }

    static func wrapUpExpandingRing(elapsed: Double) -> RibbonArc? {
        guard elapsed >= 0, elapsed <= wrapUpTicksDuration else { return nil }
        let u = min(max(elapsed / wrapUpTicksDuration, 0), 1)
        let easeOut = 1 - pow(1 - u, 3)
        let r = rhoRec + (rTrack - rhoRec) * easeOut
        let alpha = 0.9 * u
        return RibbonArc(
            radius: r,
            headAngle: -Double.pi / 2,
            length: 2 * Double.pi,
            lineWidth: 2,
            tailAlpha: alpha,
            headAlpha: alpha,
            headBloomRadius: 0
        )
    }

    static func wrapUpUnspoolRibbon(elapsed: Double) -> RibbonArc? {
        guard elapsed >= wrapUpUnspoolStart,
              elapsed <= wrapUpUnspoolStart + wrapUpUnspoolDuration else { return nil }
        let v = min(max((elapsed - wrapUpUnspoolStart) / wrapUpUnspoolDuration, 0), 1)
        let head = -Double.pi / 2 - 2 * Double.pi * v * v
        let length = 2 * Double.pi * (1 - smoothstep(0, 0.9, v))
        let alpha = 0.9 * sqrt(max(0, 1 - v))
        return RibbonArc(
            radius: rTrack,
            headAngle: head,
            length: length,
            lineWidth: 2,
            tailAlpha: alpha,
            headAlpha: alpha,
            headBloomRadius: 0
        )
    }

    static func wrapUpCoreState(elapsed: Double) -> (radius: CGFloat, crimsonMix: Double, glowOpacity: Double) {
        let shrinkT = smoothstep(0, wrapUpCoreShrinkDuration, elapsed)
        let r = rhoRec + (rho0 - rhoRec) * shrinkT
        let crimson = 1 - smoothstep(wrapUpCoreInkStart, wrapUpCoreInkStart + wrapUpCoreInkDuration, elapsed)
        return (CGFloat(r), crimson, crimson)
    }

    static func ripple(elapsed: Double, duration: Double, startAlpha: Double, lineWidth: CGFloat, isEmerald: Bool) -> RippleRing? {
        guard elapsed >= 0, elapsed <= duration else { return nil }
        let t = min(max(elapsed / duration, 0), 1)
        let easeOut = 1 - pow(1 - t, 2)
        return RippleRing(
            radius: wellRadius + (outerRadius - wellRadius) * easeOut,
            lineWidth: lineWidth,
            alpha: startAlpha * (1 - easeOut),
            isEmerald: isEmerald
        )
    }

    /// The ring that answers an absorbed memory whisper: monochrome ink
    /// leaving the well (10.5) for the rim (17) over 0.42 s, from 0.35.
    static func whisperAbsorbRipple(elapsed: Double) -> RippleRing? {
        ripple(
            elapsed: elapsed,
            duration: GlassCircleMetrics.whisperRippleDuration,
            startAlpha: GlassCircleMetrics.whisperRippleAlpha,
            lineWidth: GlassCircleMetrics.whisperRippleLineWidth,
            isEmerald: false
        )
    }
}

// MARK: - Circle Menu Content & Hover Model

enum GlassCircleMenuContent: Equatable {
    case root(
        modelName: String,
        vendor: SpeechModelVendor,
        micName: String,
        micFallback: Bool,
        holdHint: String?,
        meetingShortcut: String?,
        isFullMenu: Bool,
        micNoisy: Bool = false
    )
    case models([GlassPillModelOption])
    case mics([MicSwitcherOption], pendingName: String?, isNoisy: Bool = false, reservesNoteSpace: Bool = false)
    case meetingMenu(
        isPaused: Bool,
        isNotesOpen: Bool,
        listeningFrom: GlassPillListeningFrom,
        manager: MeetingRecorderManager?
    )
    case meetingMics([MicSwitcherOption], listeningFrom: GlassPillListeningFrom)
    case meetingBanner(isAuto: Bool, title: String, manager: MeetingRecorderManager?)
    case meetingStarting
    case meetingSaved(wordCount: Int)
    case modelReady(modelName: String)
    case words(String, isHint: Bool)
    /// The room is too loud to hear you over: out for a moment by itself.
    case noise
    /// Something Resonant just remembered, on one quiet row.
    case whisper(GlassPillWhisper)
    case issue(GlassPillIssue)

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.root(a1, b1, c1, d1, e1, f1, g1, n1), .root(a2, b2, c2, d2, e2, f2, g2, n2)):
            return a1 == a2 && b1 == b2 && c1 == c2 && d1 == d2 && e1 == e2 && f1 == f2 && g1 == g2 && n1 == n2
        case (.models(let a), .models(let b)):
            return a == b
        case let (.mics(a1, p1, n1, r1), .mics(a2, p2, n2, r2)):
            return a1 == a2 && p1 == p2 && n1 == n2 && r1 == r2
        case let (.meetingMenu(p1, n1, l1, m1), .meetingMenu(p2, n2, l2, m2)):
            return p1 == p2 && n1 == n2 && l1 == l2 && m1 === m2
        case let (.meetingMics(o1, l1), .meetingMics(o2, l2)):
            return o1 == o2 && l1 == l2
        case let (.meetingBanner(a1, t1, m1), .meetingBanner(a2, t2, m2)):
            return a1 == a2 && t1 == t2 && m1 === m2
        case (.meetingStarting, .meetingStarting):
            return true
        case (.meetingSaved(let a), .meetingSaved(let b)):
            return a == b
        case (.modelReady(let a), .modelReady(let b)):
            return a == b
        case let (.words(a1, h1), .words(a2, h2)):
            return a1 == a2 && h1 == h2
        case (.noise, .noise):
            return true
        case (.whisper(let a), .whisper(let b)):
            return a == b
        case (.issue(let a), .issue(let b)):
            return a == b
        default:
            return false
        }
    }

    var isCentred: Bool {
        switch self {
        case .words, .noise, .whisper, .issue, .meetingBanner, .meetingStarting, .meetingSaved, .modelReady:
            return true
        case .root, .models, .mics, .meetingMenu, .meetingMics:
            return false
        }
    }

    /// True when the drop renders clickable buttons or rows.
    var isInteractive: Bool {
        switch self {
        case .root, .models, .mics, .meetingMenu, .meetingMics, .meetingStarting, .meetingSaved:
            return true
        case .issue(let issue):
            return issue.isInteractive
        case .whisper(let whisper):
            return !whisper.whisper.actions(hovered: true).isEmpty
        case .meetingBanner, .modelReady, .words, .noise:
            return false
        }
    }

    var carriesVendorMark: Bool {
        switch self {
        case .root, .models:
            return true
        default:
            return false
        }
    }

    var size: CGSize {
        let width = GlassPillMenuGeometry.width
        switch self {
        case .root(_, _, _, _, _, _, let isFullMenu, _):
            return isFullMenu ? GlassCircleMetrics.fullMenuSize : GlassCircleMetrics.rootMenuSize
        case .models(let options):
            return CGSize(width: width, height: GlassPillMenuGeometry.menuHeight(rows: options.count))
        case .mics(let options, let pendingName, let isNoisy, let reservesNoteSpace):
            let reservesSpace = reservesNoteSpace || pendingName != nil || isNoisy
            let rows = GlassPillMenuContent.visibleMicOptions(options, hasNote: reservesSpace).count
            return CGSize(
                width: width,
                height: GlassPillMenuGeometry.menuHeight(
                    rows: rows,
                    extra: reservesSpace ? GlassPillMenuContent.noteHeight : 0
                )
            )
        case .meetingMenu:
            return GlassCircleMetrics.meetingMenuSize
        case .meetingMics(let options, _):
            let rows = min(options.count, GlassPillMenuContent.maxMeetingMicRows)
            return CGSize(
                width: width,
                height: CGFloat(rows) * GlassPillMenuGeometry.rowHeight
                    + 2 * GlassPillMenuGeometry.padding
                    + GlassPillMenuContent.listeningHeaderHeight
            )
        case .meetingBanner(let isAuto, let title, _):
            let prefix = isAuto ? "Auto-recording · \(title)" : "Recording · \(title)"
            let natural = GlassPillMenuContent.wordsTextWidth(prefix) + 84
            let step = GlassPillMetrics.gap
            let w = min(GlassPillMenuContent.wordsMaxWidth, max(160, (natural / step).rounded(.up) * step))
            return CGSize(width: w, height: GlassPillMetrics.height)
        case .meetingStarting:
            return CGSize(width: 192, height: GlassPillMetrics.height)
        case .meetingSaved(let wordCount):
            let text = wordCount > 0 ? "Meeting saved" : "No speech captured"
            let extra: CGFloat = wordCount > 0 ? 52 : 34
            let natural = GlassPillMenuContent.wordsTextWidth(text) + extra
            let step = GlassPillMetrics.gap
            let w = min(GlassPillMenuContent.wordsMaxWidth, max(144, (natural / step).rounded(.up) * step))
            return CGSize(width: w, height: GlassPillMetrics.height)
        case .modelReady(let modelName):
            let text = "\(modelName) is ready"
            let natural = GlassPillMenuContent.wordsTextWidth(text) + 2 * GlassPillMenuContent.wordsInset + 8
            let step = GlassPillMetrics.gap
            let w = min(GlassPillMenuContent.wordsMaxWidth, max(144, (natural / step).rounded(.up) * step))
            return CGSize(width: w, height: GlassPillMetrics.height)
        case .words(let text, _):
            return GlassPillMenuContent.wordsSize(text)
        case .noise:
            return RecordingNoiseLayout.dropSize
        case .whisper(let whisper):
            return whisper.size
        case .issue(let issue):
            return issue.size
        }
    }
}

/// Manages open/close/retarget/resize springs for the Glass Circle's drop.
@MainActor
@Observable
final class GlassCircleHoverModel {
    private(set) var isOpen = false
    private(set) var isPinned = false
    private(set) var isAnimating = false
    private(set) var outgoing: GlassCircleMenuContent?

    @ObservationIgnored private var hoveredKeys: Set<String> = []
    @ObservationIgnored private var closeTask: Task<Void, Never>?
    @ObservationIgnored private var motion = GlassPillMotion()
    @ObservationIgnored private var lastFrameTime: TimeInterval?
    @ObservationIgnored private var transitionStartedAt: TimeInterval?
    @ObservationIgnored private var lastPlacement: GlassPillMenuPlacement?
    @ObservationIgnored private var lastContent: GlassCircleMenuContent?
    @ObservationIgnored private var restingContent: GlassCircleMenuContent?
    @ObservationIgnored private var forgetScheduled = false
    @ObservationIgnored private var pauseScheduled = false
    @ObservationIgnored var reduceMotion = false
    /// Notified whenever the drop opens, closes, or switches content so the owning
    /// controller can re-sync window click-through without waiting for pointer movement.
    @ObservationIgnored var onDropStateChanged: (() -> Void)?

    static let closeGrace: Duration = .milliseconds(50)

    func open(_ content: GlassCircleMenuContent, pinned: Bool = false) {
        closeTask?.cancel()
        closeTask = nil
        let wasOpen = isOpen
        let contentChanged = lastContent != content
        if pinned {
            isPinned = true
        }
        if let lastContent, contentChanged {
            // The same row, wider or narrower (your words arriving, a
            // whisper resolving or showing Undo): the drop eases to it.
            let isWordsResize: Bool = {
                if case .words = lastContent, case .words = content { return true }
                if case .whisper = lastContent, case .whisper = content { return true }
                return false
            }()
            if isWordsResize, isOpen, !reduceMotion, let lastPlacement {
                motion.resize(from: lastPlacement)
                outgoing = nil
            } else if isOpen, motion.rise.value > 0.02, !reduceMotion, let lastPlacement {
                motion.retarget(from: lastPlacement)
                outgoing = lastContent
            }
        }
        lastContent = content
        isOpen = true
        if !wasOpen || outgoing != nil || motion.slideFrom != nil {
            if lastFrameTime == nil {
                transitionStartedAt = Date.timeIntervalSinceReferenceDate
            }
            isAnimating = true
        }
        if !wasOpen || contentChanged {
            onDropStateChanged?()
        }
    }

    func setResting(_ content: GlassCircleMenuContent?) {
        let hadResting = restingContent != nil
        restingContent = content
        if let content {
            guard !isPinned else { return }
            if !isOpen || lastContent != content {
                open(content, pinned: false)
            }
        } else {
            guard hoveredKeys.isEmpty && !isPinned else { return }
            if hadResting && isOpen {
                close()
            }
        }
    }

    /// A whisper changed width while the pointer holds it out (Undo comes
    /// out on hover): ease the drop to it. `setResting` leaves a held drop
    /// alone.
    func resizeHeldWhisper(to content: GlassCircleMenuContent) {
        guard isOpen, let lastContent, lastContent != content,
              case .whisper = lastContent, case .whisper = content else { return }
        open(content, pinned: isPinned)
    }

    func hoverMenu(_ hovering: Bool) {
        setHovered("menu", hovering)
    }

    func pointerUpdated(insideKeepOpenRegion: Bool) {
        if insideKeepOpenRegion {
            if isOpen {
                setHovered("pointer", true)
            }
        } else {
            hoveredKeys.removeAll()
            guard !isPinned else { return }
            scheduleClose()
        }
    }

    func unpinAndClose(immediately: Bool = false) {
        isPinned = false
        close(immediately: immediately)
    }

    func close(immediately: Bool = false) {
        closeTask?.cancel()
        closeTask = nil
        hoveredKeys.removeAll()
        isPinned = false
        if !immediately, let resting = restingContent, lastContent != resting {
            open(resting, pinned: false)
            return
        }
        let wasOpen = isOpen
        isOpen = false
        if immediately {
            motion = GlassPillMotion()
            lastFrameTime = nil
            transitionStartedAt = nil
            lastPlacement = nil
            lastContent = nil
            outgoing = nil
            isAnimating = false
        } else if wasOpen {
            if lastFrameTime == nil {
                transitionStartedAt = Date.timeIntervalSinceReferenceDate
            }
            isAnimating = true
        }
        if wasOpen {
            onDropStateChanged?()
        }
    }

    var activeContent: GlassCircleMenuContent? { lastContent }

    func sourceOpacity(carriesSource: Bool) -> CGFloat {
        guard carriesSource, let lastPlacement, isOpen || motion.rise.value > 0.001 else { return 1 }
        return motion.blob(toward: lastPlacement).reveal.sourceOpacity
    }

    func frame(
        toward placement: GlassPillMenuPlacement,
        at time: TimeInterval
    ) -> (blob: GlassPillBlob, contentOpacity: CGFloat, outgoingOpacity: CGFloat) {
        lastPlacement = placement
        motion.carrySlide(toward: placement)
        let dt: Double
        if let last = lastFrameTime {
            let delta = time - last
            dt = delta >= 0.002 ? min(delta, 1.0 / 30) : 0
        } else if !reduceMotion, let startedAt = transitionStartedAt, time >= startedAt, time - startedAt < 0.2 {
            dt = min(max(time - startedAt, 1.0 / 120), 1.0 / 30)
        } else {
            dt = 0
        }
        if reduceMotion {
            motion.calm(open: isOpen, dt: dt)
        } else if dt > 0 {
            motion.advance(open: isOpen, dt: dt)
        }
        if lastFrameTime == nil || dt > 0 {
            lastFrameTime = time
            transitionStartedAt = nil
        }
        if motion.slideFrom == nil { outgoing = nil }
        if !isOpen, motion.isSettled(open: false), (!reduceMotion || motion.fade <= 0) {
            forgetWhenClosed()
        } else if isOpen, motion.isSettled(open: true), (!reduceMotion || motion.fade >= 1) {
            pauseWhenSettled()
        }
        return (
            motion.blob(toward: placement),
            reduceMotion ? motion.fadeOpacity : motion.slideOpacity,
            outgoing == nil ? 0 : motion.outgoingOpacity
        )
    }

    private func setHovered(_ key: String, _ hovering: Bool) {
        if hovering {
            hoveredKeys.insert(key)
            closeTask?.cancel()
            closeTask = nil
        } else {
            hoveredKeys.remove(key)
            guard !isPinned else { return }
            scheduleClose()
        }
    }

    private func scheduleClose() {
        guard hoveredKeys.isEmpty, isOpen, !isPinned, closeTask == nil else { return }
        closeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.closeGrace)
            guard let self, !Task.isCancelled else { return }
            self.closeTask = nil
            guard self.hoveredKeys.isEmpty, self.isOpen, !self.isPinned else { return }
            if let resting = self.restingContent {
                if self.lastContent != resting {
                    self.open(resting, pinned: false)
                }
                return
            }
            self.isOpen = false
            if self.lastFrameTime == nil {
                self.transitionStartedAt = Date.timeIntervalSinceReferenceDate
            }
            self.isAnimating = true
            self.onDropStateChanged?()
        }
    }

    private func forgetWhenClosed() {
        guard !forgetScheduled else { return }
        forgetScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.forgetScheduled = false
            if !self.isOpen, self.motion.isSettled(open: false), (!self.reduceMotion || self.motion.fade <= 0) {
                self.motion = GlassPillMotion()
                self.lastPlacement = nil
                self.lastContent = nil
                self.outgoing = nil
                self.lastFrameTime = nil
                self.transitionStartedAt = nil
                self.isAnimating = false
                self.onDropStateChanged?()
            }
        }
    }

    private func pauseWhenSettled() {
        guard isAnimating, !pauseScheduled else { return }
        pauseScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pauseScheduled = false
            if self.isOpen, self.motion.isSettled(open: true), (!self.reduceMotion || self.motion.fade >= 1) {
                self.lastFrameTime = nil
                self.transitionStartedAt = nil
                self.isAnimating = false
            }
        }
    }
}

// MARK: - Presentation Model

enum GlassCircleDropMode: Equatable, Sendable {
    case none
    case root
    case fullMenu
    case models
    case mics
    case meetingMenu
    case meetingMics
}

@MainActor
@Observable
final class GlassCirclePresentationModel {
    var isPresented = false
    var surfaceStyle: GlassPillSurfaceStyle = .dark
    var renderedState: NotchOverlayState = .idle
    var meetingState: GlassPillMeetingState? = nil
    var meetingPhase: MeetingCompanionState.Phase = .hidden
    var meetingOrigin: MeetingStartOrigin = .app
    var meetingTitle: String? = nil
    var detectedAppName: String? = nil
    var detectedContinuableTitle: String? = nil
    var modelDownloadState: BottomPillModelDownloadState? = nil

    var activeModelID: String? = nil
    var activeModelName: String = "Model"
    var vendor: SpeechModelVendor = .unknown
    var micName: String = "Default Mic"
    var micFallback: Bool = false
    var noiseWarningPhase: RecordingNoiseWarning.Phase = .clear
    var meetingShortcut: String? = nil
    var isLocked: Bool = false
    var holdHint: String? = nil
    var liveWords: String? = nil
    var liveTranscriptEnabled: Bool = false

    var isNotesOpen: Bool = false
    var listeningFrom: GlassPillListeningFrom = GlassPillListeningFrom.resolve(
        micName: nil,
        captureMode: .onlineCall,
        systemDeviceName: nil,
        detectedAppName: nil,
        healthSubtype: nil,
        hasHealthWarning: false
    )
    var pendingMicName: String? = nil
    var modelReadyBannerName: String? = nil
    /// The memory whisper that is out as the circle's own drop, if any.
    var whisper: GlassPillWhisper? = nil
    var activeModelStatus: PillModelStatus? = nil
    var isPositionPinned: Bool = false
    var isFixDropSuppressed: Bool = false
    var isMeetingMenuPinned: Bool = false

    // Geometry / placement
    var edge: GlassPillGooShape.DropEdge = .above
    var lean: GlassCircleDropLayout.Lean = .leading
    var visibleFrame: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 900)
    var panelOrigin: CGPoint = .zero
    var circleFrameOnScreen: CGRect = CGRect(x: 703, y: 21, width: 34, height: 34)

    // Interactive visuals
    var dropMode: GlassCircleDropMode = .none {
        didSet { if dropMode != .mics { micNoiseLatch = .unset } }
    }
    private enum CircleMicNoiseLatch {
        case unset
        case quiet
        case noisy
    }
    @ObservationIgnored private var micNoiseLatch: CircleMicNoiseLatch = .unset

    /// Latches Circle's mic-menu footer allocation for one open `.mics` session.
    func micMenuReservesNoiseSpace(liveIsNoisy: Bool) -> Bool {
        guard dropMode == .mics else { return false }
        switch micNoiseLatch {
        case .unset:
            micNoiseLatch = liveIsNoisy ? .noisy : .quiet
            return liveIsNoisy
        case .quiet:
            return false
        case .noisy:
            return true
        }
    }
    var isHovered: Bool = false
    var isHoverDropRequested: Bool = false
    var hoverChangedAt: Date? = nil
    var hoverFromGather: Double = 1.0
    var isPressing: Bool = false
    var isDragging: Bool = false
    var dragVelocity: CGPoint = .zero
    var pointerOffsetFromCenterInPanel: CGPoint? = nil
    var pointerDistanceFromCenter: CGFloat = .infinity
    var isRimDetentLit: Bool = false
    var fullscreenIdleHidden: Bool = false
    var isInkDimmed: Bool = false
    var resetScaleOverride: CGFloat? = nil
    var resetOpacityOverride: Double? = nil
    var isMeetingRingSleepingInSilence: Bool = false

    // Lifecycle transition timestamps (seconds since reference date)
    var processingChangedAt: TimeInterval? = nil
    var processingFromGather: Double = 1.0
    var latchChangedAt: TimeInterval? = nil
    var latchTargetLocked: Bool = false
    var dictationDoneAt: TimeInterval? = nil
    var dictationPulseIntoMeetingAt: TimeInterval? = nil
    var downloadFinishedAt: TimeInterval? = nil
    /// When the ink ring for an absorbed whisper leaves the well.
    var whisperAbsorbedAt: TimeInterval? = nil
    /// A whisper's drop is flowing back in (and its ring going out): the
    /// circle stays for it even when it hides at rest.
    var isWhisperSettling: Bool = false

    var meetingStartingAt: TimeInterval? = nil
    var meetingStartingDurationWhenIgnited: Double = 0
    var meetingIgnitedFromStarting: Bool = false
    var meetingIgnitedTheta0: Double = 0
    var meetingIgnitedOmega0: Double = 0
    var meetingIgnitionAt: TimeInterval? = nil
    var meetingWrapUpAt: TimeInterval? = nil
    var meetingSavedAt: TimeInterval? = nil
    var meetingBannerActiveUntil: TimeInterval? = nil
    var meetingBannerDismissed: Bool = false

    @ObservationIgnored private var clockSettleTask: Task<Void, Never>?
    @ObservationIgnored private var meetingSilenceWakeGeneration: UInt64 = 0

    let hoverModel = GlassCircleHoverModel()

    struct ResolvedDropGeometry: Equatable {
        var content: GlassCircleMenuContent?
        var placement: GlassPillMenuPlacement?
        var edge: GlassPillGooShape.DropEdge
        var targetRectInPanelTopLeft: CGRect?

        var interactiveTargetRectInPanelTopLeft: CGRect? {
            guard let content, content.isInteractive else { return nil }
            return targetRectInPanelTopLeft
        }
    }

    private(set) var resolvedDesiredDrop: GlassCircleMenuContent? = nil
    private(set) var resolvedDropGeometry = ResolvedDropGeometry(
        content: nil,
        placement: nil,
        edge: .above,
        targetRectInPanelTopLeft: nil
    )

    var keepsOwnGlyph: Bool {
        if case .error = renderedState { return true }
        if case .processing = renderedState { return true }
        if case .done = renderedState { return true }
        if case .command(.thinking) = renderedState { return true }
        if case .command(.result) = renderedState { return true }
        if meetingPhase == .detecting || meetingState != nil { return true }
        // A whisper is Resonant speaking: its mark stays in the well.
        if whisper != nil { return true }
        return false
    }

    var isDictatingDuringMeeting: Bool {
        meetingState?.isCapturing == true && NotchCoordinator.isDictationFlowState(renderedState)
    }

    var hasActiveWorkOrOverlay: Bool {
        if NotchCoordinator.isDictationFlowState(renderedState) { return true }
        if meetingPhase == .detecting || meetingState != nil { return true }
        if modelDownloadState != nil || modelReadyBannerName != nil || activeModelStatus != nil { return true }
        if whisper != nil || isWhisperSettling { return true }
        if dropMode != .none || hoverModel.isOpen || isHovered || isPressing || isDragging { return true }
        return false
    }

    func effectiveEdge(for content: GlassCircleMenuContent?) -> GlassPillGooShape.DropEdge {
        guard let content else { return edge }
        return GlassCircleDropLayout.resolvedEdge(
            preferred: edge,
            menuHeight: content.size.height,
            circleFrameOnScreen: circleFrameOnScreen,
            visibleFrame: visibleFrame
        )
    }

    func activeTargetRectInPanelTopLeft(for content: GlassCircleMenuContent) -> CGRect {
        let p = GlassCircleDropLayout.placement(
            menuSize: content.size,
            centred: content.isCentred,
            lean: lean,
            circleFrameOnScreen: circleFrameOnScreen,
            visibleFrame: visibleFrame
        )
        return GlassCircleDropLayout.panelTopLeftRect(
            forRisingTarget: p.target,
            edge: effectiveEdge(for: content)
        )
    }

    func setPointerProximity(offset: CGPoint?, distance: CGFloat) {
        if pointerOffsetFromCenterInPanel != offset {
            pointerOffsetFromCenterInPanel = offset
        }
        if pointerDistanceFromCenter != distance {
            pointerDistanceFromCenter = distance
        }
    }

    func setHoverDropRequestedIfChanged(_ requested: Bool) {
        if isHoverDropRequested != requested {
            isHoverDropRequested = requested
        }
    }

    func setDropModeIfChanged(_ mode: GlassCircleDropMode) {
        if dropMode != mode {
            dropMode = mode
        }
    }

    func cancelClockSettleTask() {
        clockSettleTask?.cancel()
        clockSettleTask = nil
        cancelMeetingSilenceWake()
    }

    func cancelMeetingSilenceWake() {
        meetingSilenceWakeGeneration &+= 1
    }

    func armMeetingSilenceWake(meter: MeetingLiveAudioMeter) {
        meetingSilenceWakeGeneration &+= 1
        let expectedGeneration = meetingSilenceWakeGeneration
        guard isMeetingRingSleepingInSilence else { return }

        func armObservation() {
            guard isMeetingRingSleepingInSilence,
                  meetingSilenceWakeGeneration == expectedGeneration else { return }
            withObservationTracking {
                let mic = Double(meter.micLevel)
                let sys = Double(meter.systemLevel)
                if max(mic, sys) > 0.015 {
                    isMeetingRingSleepingInSilence = false
                }
            } onChange: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.meetingSilenceWakeGeneration == expectedGeneration else { return }
                    let mic = Double(meter.micLevel)
                    let sys = Double(meter.systemLevel)
                    if max(mic, sys) > 0.015 {
                        self.isMeetingRingSleepingInSilence = false
                    } else if self.isMeetingRingSleepingInSilence {
                        armObservation()
                    }
                }
            }
        }
        armObservation()
    }

    func scheduleClockSettleIfNeeded(nowRef: TimeInterval = Date.timeIntervalSinceReferenceDate) {
        clockSettleTask?.cancel()
        clockSettleTask = nil

        var earliestExpiry: TimeInterval?
        func consider(start: TimeInterval?, duration: TimeInterval) {
            guard let start else { return }
            let expiry = start + duration
            if earliestExpiry == nil || expiry < earliestExpiry! {
                earliestExpiry = expiry
            }
        }

        consider(start: hoverChangedAt?.timeIntervalSinceReferenceDate, duration: 0.25)
        consider(start: latchChangedAt, duration: 0.42)
        consider(start: dictationDoneAt, duration: 1.32)
        consider(start: dictationPulseIntoMeetingAt, duration: 0.27)
        consider(start: downloadFinishedAt, duration: 0.32)
        consider(start: meetingSavedAt, duration: 1.22)
        consider(start: meetingIgnitionAt, duration: 1.20)
        consider(start: whisperAbsorbedAt, duration: GlassCircleMetrics.whisperRippleDuration + 0.07)

        guard let earliestExpiry else { return }
        let waitSeconds = max(0.01, earliestExpiry - nowRef)
        clockSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(waitSeconds))
            guard let self, !Task.isCancelled else { return }
            self.clockSettleTask = nil
            let now = Date.timeIntervalSinceReferenceDate
            if let hoverAt = self.hoverChangedAt, now - hoverAt.timeIntervalSinceReferenceDate >= 0.24 {
                self.hoverFromGather = self.isHovered ? 0.0 : 1.0
                self.hoverChangedAt = nil
            }
            if let latchAt = self.latchChangedAt, now - latchAt >= 0.40 {
                self.latchChangedAt = nil
            }
            if let doneAt = self.dictationDoneAt, now - doneAt >= 1.30 {
                self.dictationDoneAt = nil
            }
            if let pulseAt = self.dictationPulseIntoMeetingAt, now - pulseAt >= 0.25 {
                self.dictationPulseIntoMeetingAt = nil
            }
            if let dlAt = self.downloadFinishedAt, now - dlAt >= 0.30 {
                self.downloadFinishedAt = nil
            }
            if let savedAt = self.meetingSavedAt, now - savedAt >= 1.20 {
                self.meetingSavedAt = nil
            }
            if let ignitedAt = self.meetingIgnitionAt, now - ignitedAt >= 1.18 {
                self.meetingIgnitionAt = nil
            }
            if let whisperAt = self.whisperAbsorbedAt, now - whisperAt >= GlassCircleMetrics.whisperRippleDuration + 0.05 {
                self.whisperAbsorbedAt = nil
            }
            self.scheduleClockSettleIfNeeded(nowRef: now)
        }
    }

    func syncHoverMark(to hovering: Bool) {
        guard isHovered != hovering else { return }
        let now = Date()
        if let hoverChangedAt {
            let currentElapsed = now.timeIntervalSince(hoverChangedAt)
            let dur = isHovered ? 0.16 : 0.22
            hoverFromGather = GlassPillProcessingMark.gather(
                from: hoverFromGather,
                working: !isHovered,
                elapsed: currentElapsed,
                reduceMotion: hoverModel.reduceMotion,
                duration: dur
            )
        } else {
            hoverFromGather = isHovered ? 0.0 : 1.0
        }
        isHovered = hovering
        hoverChangedAt = now
        scheduleClockSettleIfNeeded(nowRef: now.timeIntervalSinceReferenceDate)
    }

    func currentMarkGather(at date: Date, reduceMotion: Bool) -> Double {
        if keepsOwnGlyph { return 1 }
        guard let hoverChangedAt else {
            return isHovered ? 0 : 1
        }
        // gather == 1 is Resonant dots; gather == 0 is maker logo.
        let showingResonant = !isHovered
        let dur = reduceMotion ? GlassPillProcessingMark.steadyDuration : (isHovered ? 0.16 : 0.22)
        return GlassPillProcessingMark.gather(
            from: hoverFromGather,
            working: showingResonant,
            elapsed: date.timeIntervalSince(hoverChangedAt),
            reduceMotion: reduceMotion,
            duration: dur
        )
    }

    func shouldAnimateCircleClock(at time: TimeInterval) -> Bool {
        if isDragging || isPressing { return true }
        if let hoverChangedAt, time - hoverChangedAt.timeIntervalSinceReferenceDate < 0.25 {
            return true
        }
        switch renderedState {
        case .recording, .processing, .command(.listening), .command(.thinking):
            return true
        case .done, .command(.result):
            if let dictationDoneAt, time - dictationDoneAt < 1.3 {
                return true
            }
        default:
            break
        }
        if let dl = modelDownloadState, dl.progress == nil { return true }
        if meetingPhase == .detecting { return true }
        if let meetingState {
            switch meetingState {
            case .starting, .saving: return true
            case .recording(_, let isPaused, _, _):
                if isPaused { return false }
                if let ignitedAt = meetingIgnitionAt, time - ignitedAt < 1.15 { return true }
                if let pulseAt = dictationPulseIntoMeetingAt, time - pulseAt < 0.25 { return true }
                return !isMeetingRingSleepingInSilence
            case .saved:
                if let meetingSavedAt, time - meetingSavedAt < 1.2 { return true }
                return false
            case .error: return false
            }
        }
        if let latchChangedAt, time - latchChangedAt < 0.4 { return true }
        if let dictationDoneAt, time - dictationDoneAt < 1.3 { return true }
        if let dictationPulseIntoMeetingAt, time - dictationPulseIntoMeetingAt < 0.25 { return true }
        if let downloadFinishedAt, time - downloadFinishedAt < 0.3 { return true }
        if let whisperAbsorbedAt, time - whisperAbsorbedAt < GlassCircleMetrics.whisperRippleDuration + 0.05 { return true }
        return false
    }

    func circleClockInterval(at time: TimeInterval) -> TimeInterval {
        // 60 fps for active dictation/transitions; 30 fps for steady meeting recording; scaled under load.
        let baseInterval: TimeInterval
        let isDictationActive: Bool = switch renderedState {
        case .recording, .processing, .command(.listening), .command(.thinking): true
        default: false
        }
        if isDictationActive
            || isDragging
            || isPressing
            || (hoverChangedAt.map { time - $0.timeIntervalSinceReferenceDate < 0.25 } ?? false)
            || (latchChangedAt.map { time - $0 < 0.4 } ?? false)
            || (dictationDoneAt.map { time - $0 < 1.3 } ?? false)
            || (dictationPulseIntoMeetingAt.map { time - $0 < 0.25 } ?? false)
            || (meetingIgnitionAt.map { time - $0 < 1.15 } ?? false)
            || (whisperAbsorbedAt.map { time - $0 < GlassCircleMetrics.whisperRippleDuration + 0.05 } ?? false)
        {
            baseInterval = 1.0 / 60.0
        } else {
            baseInterval = 1.0 / 30.0
        }
        return SystemLoadMonitor.shared.level.animationInterval(baseInterval)
    }

    func rootMenuContent(isFullMenu: Bool) -> GlassCircleMenuContent {
        let isListening: Bool = switch renderedState {
        case .recording, .command(.listening): true
        default: false
        }
        return GlassCircleMenuContent.root(
            modelName: activeModelName,
            vendor: vendor,
            micName: micName,
            micFallback: micFallback,
            holdHint: isListening ? holdHint : nil,
            meetingShortcut: meetingShortcut,
            isFullMenu: isFullMenu,
            micNoisy: noiseWarningPhase != .clear
        )
    }

    func desiredDropContent(appState: AppState) -> GlassCircleMenuContent? {
        if let readyName = modelReadyBannerName {
            return .modelReady(modelName: readyName)
        }

        switch dropMode {
        case .fullMenu:
            return rootMenuContent(isFullMenu: true)
        case .models:
            let opts = GlassPillMenuProvider.modelOptions(appState: appState)
            return opts.isEmpty ? rootMenuContent(isFullMenu: false) : .models(opts)
        case .mics:
            let opts = GlassPillMenuProvider.dictationMicOptions(appState: appState)
            guard !opts.isEmpty else { return rootMenuContent(isFullMenu: false) }
            let liveNoisy = noiseWarningPhase != .clear
            let reserves = micMenuReservesNoiseSpace(liveIsNoisy: liveNoisy)
            return .mics(opts, pendingName: pendingMicName, isNoisy: reserves && liveNoisy, reservesNoteSpace: reserves)
        case .meetingMenu:
            guard case .recording(_, let isPaused, _, _) = meetingState else { return nil }
            return .meetingMenu(
                isPaused: isPaused,
                isNotesOpen: isNotesOpen,
                listeningFrom: listeningFrom,
                manager: appState.meetingRecorderManager
            )
        case .meetingMics:
            let opts = GlassPillMenuProvider.meetingMicOptions(appState: appState, includeAuto: true, maxRows: GlassPillMenuContent.maxMeetingMicRows)
            return .meetingMics(opts, listeningFrom: listeningFrom)
        case .root:
            return rootMenuContent(isFullMenu: false)
        case .none:
            break
        }

        // A memory whisper comes out by itself, like the "is ready" banner,
        // unless a menu you opened is out.
        if let whisper, !NotchCoordinator.isDictationFlowState(renderedState) {
            return .whisper(whisper)
        }

        if meetingPhase == .detecting, !isFixDropSuppressed {
            return .issue(GlassPillIssue.makeDetectedMeeting(
                title: meetingTitle,
                appName: detectedAppName,
                continuableTitle: detectedContinuableTitle
            ))
        }
        if let issue = GlassPillMenuProvider.issue(
            appState: appState,
            state: renderedState,
            downloadState: modelDownloadState,
            meetingState: meetingState
        ) {
            if isFixDropSuppressed && !isHoverDropRequested {
                return nil
            }
            return .issue(issue)
        }
        if let modelIssue = GlassPillMenuProvider.modelStatusIssue(appState: appState) {
            if isFixDropSuppressed && !isHoverDropRequested {
                return nil
            }
            return .issue(modelIssue)
        }
        if isHoverDropRequested {
            if let dl = modelDownloadState {
                let fallbackSolution: GlassPillIssue.Solution? = (
                    appState.meetingBackendDownloader.activeKind == nil
                        && appState.modelRegistry.stagedDownloadModelID == nil
                        ? appState.fallbackDictationModelOption().map {
                            GlassPillIssue.Solution(label: "Use \($0.name)", fix: .switchModel(id: $0.id, retryPendingAudio: false))
                        }
                        : nil
                )
                let fix = GlassPillIssue(
                    message: dl.statusText,
                    detail: dl.detailText,
                    solution: fallbackSolution,
                    progress: dl.progress,
                    showsDismiss: fallbackSolution != nil
                )
                return .issue(fix)
            }
            if case .processing = renderedState {
                return .words("Transcribing…", isHint: true)
            }
            if let meetingState {
                switch meetingState {
                case .starting:
                    return .meetingStarting
                case .recording(_, let isPaused, _, _):
                    return .meetingMenu(
                        isPaused: isPaused,
                        isNotesOpen: isNotesOpen,
                        listeningFrom: listeningFrom,
                        manager: appState.meetingRecorderManager
                    )
                case .saving:
                    let notepad = appState.meetingRecorderManager?.notepad
                    let activeStage = notepad?.processingStages.first(where: { $0.status == .active })?.title
                        ?? notepad?.processingHeadline
                        ?? "Saving meeting…"
                    return .words(activeStage, isHint: true)
                case .saved(_, let wordCount, _):
                    return .meetingSaved(wordCount: wordCount)
                case .error:
                    break
                }
            }
            return rootMenuContent(isFullMenu: false)
        }

        if let meetingState, !NotchCoordinator.isDictationFlowState(renderedState) {
            switch meetingState {
            case .saved(_, let wordCount, _):
                return .meetingSaved(wordCount: wordCount)
            case .recording(let title, _, _, _):
                if !meetingBannerDismissed,
                   let until = meetingBannerActiveUntil,
                   Date.timeIntervalSinceReferenceDate < until {
                    let displayTitle = (title?.isEmpty == false ? title! : (detectedAppName ?? "Meeting"))
                    return .meetingBanner(
                        isAuto: meetingOrigin == .automatic,
                        title: displayTitle,
                        manager: appState.meetingRecorderManager
                    )
                }
            default:
                break
            }
        }

        let isListening: Bool = switch renderedState {
        case .recording, .command(.listening): true
        default: false
        }
        if isListening,
           liveTranscriptEnabled,
           let words = liveWords,
           !words.isEmpty {
            return .words(BottomDictationPill.streamingTail(words), isHint: false)
        }
        if isListening, noiseWarningPhase == .announcing {
            return .noise
        }
        return nil
    }

    /// Single source of truth for the drop content currently shown (used by both `GlassCircleView`
    /// and `GlassCircleController` hit-testing so rendering and click-through never diverge).
    var visibleDropContent: GlassCircleMenuContent? {
        if let desired = resolvedDesiredDrop {
            return desired
        }
        return hoverModel.isAnimating ? hoverModel.activeContent : nil
    }

    func refreshResolvedDropGeometry() {
        let content = visibleDropContent
        let nextGeometry: ResolvedDropGeometry
        if let content {
            let resolvedEdge = effectiveEdge(for: content)
            let placement = GlassCircleDropLayout.placement(
                menuSize: content.size,
                centred: content.isCentred,
                lean: lean,
                circleFrameOnScreen: circleFrameOnScreen,
                visibleFrame: visibleFrame
            )
            let targetRect = GlassCircleDropLayout.panelTopLeftRect(
                forRisingTarget: placement.target,
                edge: resolvedEdge
            )
            nextGeometry = ResolvedDropGeometry(
                content: content,
                placement: placement,
                edge: resolvedEdge,
                targetRectInPanelTopLeft: targetRect
            )
        } else {
            nextGeometry = ResolvedDropGeometry(
                content: nil,
                placement: nil,
                edge: edge,
                targetRectInPanelTopLeft: nil
            )
        }
        if resolvedDropGeometry != nextGeometry {
            resolvedDropGeometry = nextGeometry
        }
    }

    func clearResolvedDrop() {
        if resolvedDesiredDrop != nil {
            resolvedDesiredDrop = nil
        }
        refreshResolvedDropGeometry()
    }

    func syncHoverLifecycle(appState: AppState, reduceMotion: Bool) {
        hoverModel.reduceMotion = reduceMotion
        let desired = desiredDropContent(appState: appState)
        let desiredChanged = resolvedDesiredDrop != desired
        if desiredChanged {
            resolvedDesiredDrop = desired
            refreshResolvedDropGeometry()
        }
        let pinned = hoverModel.isPinned
            || dropMode == .fullMenu
            || (isMeetingMenuPinned && meetingState?.isCapturing == true)
        if let desired {
            let isResting = !isHoverDropRequested && dropMode == .none
            if isResting {
                hoverModel.setResting(desired)
                hoverModel.resizeHeldWhisper(to: desired)
            } else {
                hoverModel.setResting(nil)
                hoverModel.open(desired, pinned: pinned)
            }
        } else {
            hoverModel.setResting(nil)
            if !hoverModel.isPinned {
                hoverModel.close()
            } else {
                hoverModel.unpinAndClose()
            }
        }
        refreshResolvedDropGeometry()
    }
}

// MARK: - Circle Menu View

struct GlassCircleMenuView: View {
    let content: GlassCircleMenuContent
    let edge: GlassPillGooShape.DropEdge
    let lean: GlassCircleDropLayout.Lean
    let carriedVendor: SpeechModelVendor?
    var liveAudioMeter: MeetingLiveAudioMeter? = nil

    var onPickModel: (GlassPillModelOption) -> Void = { _ in }
    var onPickMic: (MicSwitcherOption) -> Void = { _ in }
    var onOpenModels: () -> Void = {}
    var onOpenMics: () -> Void = {}
    var onStartMeeting: () -> Void = {}
    var onSwitchToPill: () -> Void = {}
    var onMeetingAction: (GlassPillMeetingQuickAction) -> Void = { _ in }
    var onOpenMeetingMics: () -> Void = {}
    var onCancelStartingMeeting: () -> Void = {}
    var onOpenSavedMeeting: () -> Void = {}
    var onFix: (GlassPillIssue.Solution) -> Void = { _ in }
    var onDismissIssue: () -> Void = {}
    var onWhisperAction: (MemoryWhisper.Action) -> Void = { _ in }

    @Environment(\.glassPillMenuReveal) private var reveal
    @Environment(\.glassPillPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let modelIconScale: CGFloat = 0.72
    private static let micIconSize: CGFloat = 10

    var body: some View {
        let mirrored = lean.mirroredRows
        switch content {
        case .root(
            let modelName,
            let vendor,
            let micName,
            let micFallback,
            let holdHint,
            let meetingShortcut,
            let isFullMenu,
            let micNoisy
        ):
            rootMenuBody(
                modelName: modelName,
                vendor: vendor,
                micName: micName,
                micFallback: micFallback,
                micNoisy: micNoisy,
                holdHint: holdHint,
                meetingShortcut: meetingShortcut,
                isFullMenu: isFullMenu,
                mirrored: mirrored
            )

        case .models(let options):
            GlassPillMenuView(
                content: .models(options),
                liveAudioMeter: liveAudioMeter,
                mirroredOverride: mirrored,
                onPickModel: onPickModel,
                onPickMic: onPickMic,
                onFix: onFix,
                onDismissIssue: onDismissIssue
            )

        case .mics(let options, let pendingName, let isNoisy, let reservesNoteSpace):
            GlassPillMenuView(
                content: .mics(options, pendingName: pendingName, isNoisy: isNoisy, reservesNoteSpace: reservesNoteSpace),
                liveAudioMeter: liveAudioMeter,
                mirroredOverride: mirrored,
                onPickModel: onPickModel,
                onPickMic: onPickMic,
                onFix: onFix,
                onDismissIssue: onDismissIssue
            )

        case .meetingMenu(let isPaused, let isNotesOpen, let listeningFrom, let manager):
            meetingMenuBody(
                isPaused: isPaused,
                isNotesOpen: isNotesOpen,
                listeningFrom: listeningFrom,
                manager: manager
            )

        case .meetingMics(let options, let listeningFrom):
            GlassPillMenuView(
                content: .meetingMics(options, listeningFrom: listeningFrom),
                liveAudioMeter: liveAudioMeter,
                mirroredOverride: mirrored,
                onPickModel: onPickModel,
                onPickMic: onPickMic,
                onFix: onFix,
                onDismissIssue: onDismissIssue
            )

        case .meetingBanner(let isAuto, let title, let manager):
            let prefix = isAuto ? "Auto-recording · \(title)" : "Recording · \(title)"
            HStack(spacing: GlassPillMetrics.gap) {
                Text(prefix)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let manager {
                    GlassPillMeetingElapsedLabel(manager: manager)
                }
            }
            .padding(.horizontal, GlassPillMenuContent.wordsInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .glassPillMaterialise(reveal, centreY: GlassPillMetrics.height / 2)
            .mask { GlassPillWipe(reveal: reveal) }

        case .meetingStarting:
            HStack(spacing: GlassPillMetrics.gap) {
                Text("Getting ready")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.primary)
                    .lineLimit(1)
                GlassPillFixButton(label: "Cancel", action: onCancelStartingMeeting)
            }
            .padding(.horizontal, GlassPillMenuContent.wordsInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .glassPillMaterialise(reveal, centreY: GlassPillMetrics.height / 2)
            .mask { GlassPillWipe(reveal: reveal) }

        case .meetingSaved(let wordCount):
            Button(action: onOpenSavedMeeting) {
                HStack(spacing: GlassPillMetrics.gap) {
                    Text(wordCount > 0 ? "Meeting saved" : "No speech captured")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.primary)
                        .lineLimit(1)
                    if wordCount > 0 {
                        Image(systemName: "arrow.up.forward")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.detail)
                    }
                }
                .padding(.horizontal, GlassPillMenuContent.wordsInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .glassPillMaterialise(reveal, centreY: GlassPillMetrics.height / 2)
            .mask { GlassPillWipe(reveal: reveal) }

        case .modelReady(let modelName):
            GlassPillWordsStream(text: "\(modelName) is ready", isHint: false)
                .glassPillMaterialise(reveal, centreY: GlassPillMetrics.height / 2)
                .mask { GlassPillWipe(reveal: reveal) }

        case .words(let text, let isHint):
            GlassPillWordsStream(text: text, isHint: isHint)
                .glassPillMaterialise(reveal, centreY: GlassPillMetrics.height / 2)
                .mask { GlassPillWipe(reveal: reveal) }

        case .noise:
            GlassPillNoiseNotice()
                .glassPillMaterialise(reveal, centreY: GlassPillMetrics.height / 2)
                .mask { GlassPillWipe(reveal: reveal) }

        case .whisper(let whisper):
            GlassPillWhisperRow(whisper: whisper, onAction: onWhisperAction)
                .glassPillMaterialise(reveal, centreY: GlassPillMetrics.height / 2)
                .mask { GlassPillWipe(reveal: reveal) }

        case .issue(let issue):
            GlassPillMenuView(
                content: .issue(issue),
                liveAudioMeter: liveAudioMeter,
                onPickModel: onPickModel,
                onPickMic: onPickMic,
                onFix: onFix,
                onDismissIssue: onDismissIssue
            )
        }
    }

    @ViewBuilder
    private func rootMenuBody(
        modelName: String,
        vendor: SpeechModelVendor,
        micName: String,
        micFallback: Bool,
        micNoisy: Bool,
        holdHint: String?,
        meetingShortcut: String?,
        isFullMenu: Bool,
        mirrored: Bool
    ) -> some View {
        let rowHeight = GlassPillMenuGeometry.rowHeight
        let pad = GlassPillMenuGeometry.padding
        let rowInset = GlassPillMenuGeometry.rowInset
        let disc = GlassPillMetrics.disc

        let menuHeight = isFullMenu ? GlassCircleMetrics.fullMenuSize.height : GlassCircleMetrics.rootMenuSize.height
        let modelRowY: CGFloat = edge == .below ? (pad + rowHeight / 2) : (menuHeight - pad - rowHeight / 2)

        VStack(spacing: 0) {
            if edge == .below {
                modelMenuRow(modelName: modelName, vendor: vendor, mirrored: mirrored, iconOpacity: reveal.carrying ? 0 : 1)
                    .glassPillMaterialise(reveal, centreY: pad + 0.5 * rowHeight)
                micMenuRow(micName: micName, micFallback: micFallback, micNoisy: micNoisy, mirrored: mirrored)
                    .glassPillMaterialise(reveal, centreY: pad + 1.5 * rowHeight)
                thirdRootRow(holdHint: holdHint, meetingShortcut: meetingShortcut, mirrored: mirrored)
                    .glassPillMaterialise(reveal, centreY: pad + 2.5 * rowHeight)
                if isFullMenu {
                    hairlineDivider
                        .glassPillMaterialise(reveal, centreY: pad + 3 * rowHeight + 4.5)
                    switchToPillRow(mirrored: mirrored)
                        .glassPillMaterialise(reveal, centreY: pad + 3.5 * rowHeight + 9)
                }
            } else {
                if isFullMenu {
                    switchToPillRow(mirrored: mirrored)
                        .glassPillMaterialise(reveal, centreY: pad + 0.5 * rowHeight)
                    hairlineDivider
                        .glassPillMaterialise(reveal, centreY: pad + 1 * rowHeight + 4.5)
                    let base = pad + 1 * rowHeight + 9
                    thirdRootRow(holdHint: holdHint, meetingShortcut: meetingShortcut, mirrored: mirrored)
                        .glassPillMaterialise(reveal, centreY: base + 0.5 * rowHeight)
                    micMenuRow(micName: micName, micFallback: micFallback, micNoisy: micNoisy, mirrored: mirrored)
                        .glassPillMaterialise(reveal, centreY: base + 1.5 * rowHeight)
                    modelMenuRow(modelName: modelName, vendor: vendor, mirrored: mirrored, iconOpacity: reveal.carrying ? 0 : 1)
                        .glassPillMaterialise(reveal, centreY: base + 2.5 * rowHeight)
                } else {
                    thirdRootRow(holdHint: holdHint, meetingShortcut: meetingShortcut, mirrored: mirrored)
                        .glassPillMaterialise(reveal, centreY: pad + 0.5 * rowHeight)
                    micMenuRow(micName: micName, micFallback: micFallback, micNoisy: micNoisy, mirrored: mirrored)
                        .glassPillMaterialise(reveal, centreY: pad + 1.5 * rowHeight)
                    modelMenuRow(modelName: modelName, vendor: vendor, mirrored: mirrored, iconOpacity: reveal.carrying ? 0 : 1)
                        .glassPillMaterialise(reveal, centreY: pad + 2.5 * rowHeight)
                }
            }
        }
        .padding(pad)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge == .below ? .top : .bottom)
        .mask { GlassPillWipe(reveal: reveal) }
        .overlay {
            if reveal.carrying, carriedVendor == vendor || carriedVendor == nil {
                let slot = pad + rowInset + disc / 2
                let width = GlassPillMenuGeometry.width
                let rowCentre = CGPoint(x: mirrored ? width - slot : slot, y: modelRowY)
                GlassPillMenuView.modelIcon(vendor)
                    .frame(width: disc, height: disc)
                    .scaleEffect(reveal.carriedScale(from: 1 / Self.modelIconScale) / max(reveal.scale, 0.01))
                    .position(reveal.carriedCentre(row: rowCentre))
                    .opacity(reveal.carriedOpacity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isFullMenu ? "Glass Circle menu" : "Model and controls")
    }

    private func modelMenuRow(
        modelName: String,
        vendor: SpeechModelVendor,
        mirrored: Bool,
        iconOpacity: CGFloat
    ) -> some View {
        GlassCircleInteractiveRow(
            title: modelName,
            detail: vendor.displayName,
            trailingChevron: true,
            mirrored: mirrored,
            iconOpacity: iconOpacity,
            action: onOpenModels
        ) {
            GlassPillMenuView.modelIcon(vendor)
        }
    }

    private func micMenuRow(
        micName: String,
        micFallback: Bool,
        micNoisy: Bool,
        mirrored: Bool
    ) -> some View {
        GlassCircleInteractiveRow(
            title: MicLabelFormatter.compactName(micName, maxCharacters: 22),
            accessibilityLabelOverride: micNoisy ? "\(micName). \(RecordingNoiseCopy.title)" : nil,
            trailingChevron: true,
            mirrored: mirrored,
            action: onOpenMics
        ) {
            RecordingNoiseGlyph(
                symbolName: micFallback ? "mic.badge.xmark" : "mic",
                ink: micFallback ? palette.warning : palette.micSelected,
                tint: palette.warning,
                isNoisy: micNoisy && !micFallback
            )
            .font(.system(size: Self.micIconSize, weight: .medium))
        }
    }

    @ViewBuilder
    private func thirdRootRow(
        holdHint: String?,
        meetingShortcut: String?,
        mirrored: Bool
    ) -> some View {
        if let holdHint, !holdHint.isEmpty {
            Text(holdHint)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.hint)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: mirrored ? .trailing : .leading)
                .padding(.horizontal, GlassPillMenuGeometry.rowInset)
                .frame(height: GlassPillMenuGeometry.rowHeight)
        } else {
            GlassCircleInteractiveRow(
                title: "Record meeting",
                detail: meetingShortcut,
                trailingChevron: false,
                mirrored: mirrored,
                action: onStartMeeting
            ) {
                ZStack {
                    Circle()
                        .strokeBorder(palette.ink.opacity(0.32), lineWidth: 1)
                        .frame(width: 12, height: 12)
                    Circle()
                        .fill(GlassPillMeetingColors.crimson)
                        .frame(width: 5.5, height: 5.5)
                }
            }
        }
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(palette.fixBorder)
            .frame(height: 0.5)
            .padding(.horizontal, GlassPillMenuGeometry.rowInset)
            .frame(height: GlassCircleMetrics.fullMenuHairlineHeight)
    }

    private func switchToPillRow(mirrored: Bool) -> some View {
        GlassCircleInteractiveRow(
            title: "Use Glass Pill",
            mirrored: mirrored,
            action: onSwitchToPill
        ) {
            Capsule(style: .continuous)
                .strokeBorder(palette.primary, lineWidth: 1.1)
                .frame(width: 14, height: 8)
        }
    }

    @ViewBuilder
    private func meetingMenuBody(
        isPaused: Bool,
        isNotesOpen: Bool,
        listeningFrom: GlassPillListeningFrom,
        manager: MeetingRecorderManager?
    ) -> some View {
        let block = meetingListeningBlock(
            isPaused: isPaused,
            listeningFrom: listeningFrom,
            manager: manager
        )
        let bar = GlassPillMeetingQuickBar(
            isPaused: isPaused,
            isNotesOpen: isNotesOpen,
            showsFlag: true,
            width: GlassPillMenuGeometry.width,
            onAction: onMeetingAction
        )
        let divider = Rectangle()
            .fill(palette.fixBorder)
            .frame(height: 0.5)
            .padding(.horizontal, GlassPillMenuGeometry.rowInset)
            .frame(height: GlassCircleMetrics.meetingMenuHairlineHeight)

        VStack(spacing: 0) {
            if edge == .below {
                bar
                    .glassPillMaterialise(reveal, centreY: 17)
                divider
                    .glassPillMaterialise(reveal, centreY: 36.5)
                block
                    .glassPillMaterialise(reveal, centreY: 66)
            } else {
                block
                    .glassPillMaterialise(reveal, centreY: 27)
                divider
                    .glassPillMaterialise(reveal, centreY: 56.5)
                bar
                    .glassPillMaterialise(reveal, centreY: 76)
            }
        }
        .frame(width: GlassCircleMetrics.meetingMenuSize.width, height: GlassCircleMetrics.meetingMenuSize.height)
        .mask { GlassPillWipe(reveal: reveal) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Meeting controls and sources")
    }

    private func meetingListeningBlock(
        isPaused: Bool,
        listeningFrom: GlassPillListeningFrom,
        manager: MeetingRecorderManager?
    ) -> some View {
        let micColor: Color = listeningFrom.micStatus == .silentWarning
            ? palette.warning
            : GlassPillMeetingColors.micAccent
        let systemColor: Color = switch listeningFrom.systemStatus {
        case .active: GlassPillMeetingColors.systemAccent
        case .silentWarning: palette.warning
        case .disabled: palette.detail
        }
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(isPaused ? "PAUSED" : "RECORDING")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(palette.detail)
                Spacer(minLength: 4)
                if let manager {
                    GlassPillMeetingElapsedLabel(manager: manager)
                }
            }

            Button(action: onOpenMeetingMics) {
                HStack(spacing: 6) {
                    GlassPillListeningDot(
                        color: micColor,
                        levelProvider: listeningFrom.micStatus == .silentWarning
                            ? nil
                            : liveAudioMeter.map { meter in { meter.micLevel } }
                    )
                    Text("You")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.detail)
                    Spacer(minLength: 6)
                    Text(listeningFrom.micLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(listeningFrom.micStatus == .silentWarning ? palette.warning : palette.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()

            HStack(spacing: 6) {
                GlassPillListeningDot(
                    color: systemColor,
                    levelProvider: (listeningFrom.systemStatus == .disabled || listeningFrom.systemStatus == .silentWarning)
                        ? nil
                        : liveAudioMeter.map { meter in { meter.systemLevel } }
                )
                Text("Them")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.detail)
                Spacer(minLength: 6)
                Text(listeningFrom.systemLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(listeningFrom.systemStatus == .silentWarning ? palette.warning : palette.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, GlassPillMenuGeometry.rowInset)
        .padding(.vertical, 3)
        .frame(height: GlassCircleMetrics.meetingMenuHeaderHeight, alignment: .center)
    }
}

private struct GlassCircleInteractiveRow<Icon: View>: View {
    let title: String
    var detail: String? = nil
    var accessibilityLabelOverride: String? = nil
    var trailingChevron: Bool = false
    var isEnabled: Bool = true
    var mirrored: Bool = false
    var iconOpacity: CGFloat = 1
    var action: () -> Void
    @ViewBuilder var icon: () -> Icon

    @State private var isHovered = false
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        Button {
            if isEnabled { action() }
        } label: {
            HStack(spacing: GlassPillMetrics.gap) {
                if mirrored {
                    trailingSlot
                    if let detail {
                        Text(detail)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.detail)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    Spacer(minLength: 0)
                    titleLabel
                    iconSlot
                } else {
                    iconSlot
                    titleLabel
                    Spacer(minLength: 0)
                    if let detail {
                        Text(detail)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.detail)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    trailingSlot
                }
            }
            .padding(.horizontal, GlassPillMenuGeometry.rowInset)
            .frame(height: GlassPillMenuGeometry.rowHeight)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(
                    cornerRadius: GlassPillMenuGeometry.cornerRadius - GlassPillMenuGeometry.padding,
                    style: .continuous
                )
                .fill(palette.rowHover.opacity(isHovered && isEnabled ? 1 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in isHovered = hovering }
        }
        .clickableCursor()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(resolvedAccessibilityLabel)
        .accessibilityAddTraits(.isButton)
    }

    private var resolvedAccessibilityLabel: String {
        if let accessibilityLabelOverride {
            return accessibilityLabelOverride
        }
        if let detail {
            return "\(title), \(detail)"
        }
        return title
    }

    private var iconSlot: some View {
        icon()
            .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
            .opacity(iconOpacity)
    }

    private var titleLabel: some View {
        Text(title)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(isEnabled ? palette.rowTitleSelected : palette.detail.opacity(0.55))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    @ViewBuilder
    private var trailingSlot: some View {
        if trailingChevron {
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(palette.detail)
                .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
        } else {
            Color.clear
                .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
        }
    }
}

// MARK: - Circle Well & Track Surfaces

/// Renders strictly centered ink for the Resonant mark or a vendor mark inside a 34 × 34 circle.
/// Exposed internally so tests can verify optical centering <= 0.25 pt at 4x across all palettes and morphs.
struct GlassCircleWellMarkSurface: View {
    let vendor: SpeechModelVendor
    let gather: Double
    var chaseAngle: Double? = nil
    var steady: Bool = false
    var liftScale: CGFloat = 1.0
    var palette: GlassPillPalette = .darkHud

    var body: some View {
        let frame = Self.makeFrame(gather: gather, chaseAngle: chaseAngle, steady: steady)
        ZStack {
            GlassPillDiscMark.draw(vendor: vendor, frame: frame, ink: palette.ink)
                .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)
        }
        .frame(width: GlassCircleMetrics.diameter, height: GlassCircleMetrics.diameter)
        .scaleEffect(liftScale, anchor: .center)
        .environment(\.glassPillPalette, palette)
    }

    private static func makeFrame(
        gather: Double,
        chaseAngle: Double?,
        steady: Bool
    ) -> GlassPillProcessingMark.Frame {
        if let chaseAngle {
            return GlassPillProcessingMark.frame(gather: gather, angle: chaseAngle, steady: steady)
        }
        let g = min(max(gather, 0), 1)
        guard g > 0.001 else { return .logo }

        func clamp(_ x: Double) -> Double { min(max(x, 0), 1) }
        func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double {
            let t = clamp((x - a) / (b - a))
            return t * t * (3 - 2 * t)
        }

        let s = GlassPillProcessingMark.scale
        let away = steady ? g : smooth(0, 0.5, g)
        var dots: [GlassPillProcessingMark.Dot] = []
        for (index, ring) in GlassPillProcessingMark.rings.enumerated() {
            if index == 0 {
                let shown = steady ? g : smooth(0.15, 0.55, g)
                dots.append(GlassPillProcessingMark.Dot(
                    centre: .zero,
                    radius: ring.dot * s * (steady ? 1 : 0.6 + 0.4 * shown),
                    opacity: ring.opacity * shown
                ))
                continue
            }
            let outT = steady ? 1 : clamp((g - 0.25) / 0.75)
            let out = 1 - pow(1 - outT, 3)
            let shown = steady ? g : smooth(0.25, 0.7, g)
            let swirl = steady ? 0 : (1 - out) * .pi * 0.75 * Double(index)
            for k in 0..<ring.count {
                let local = Double(k) / Double(ring.count) * 2 * .pi
                let a = local - .pi / 2 - swirl
                // Idle and hover marks keep all outer dots at uniform opacity so the 6-dot ring stays optically centered.
                dots.append(GlassPillProcessingMark.Dot(
                    centre: CGPoint(x: cos(a) * ring.radius * s * out, y: sin(a) * ring.radius * s * out),
                    radius: ring.dot * s,
                    opacity: ring.opacity * shown
                ))
            }
        }
        return GlassPillProcessingMark.Frame(
            vendorOpacity: 1 - away,
            vendorScale: steady ? 1 : 1 - 0.15 * away,
            dots: dots
        )
    }
}

@MainActor
private final class GlassCircleVoiceRingController {
    var model = GlassCircleVoiceRingModel()
    private var lastStepTime: TimeInterval = 0

    func stepIfNeeded(
        isDictation: Bool,
        isMeetingRec: Bool,
        level: Double,
        time: TimeInterval,
        steady: Bool
    ) {
        guard isDictation || isMeetingRec else {
            if lastStepTime != 0 || !model.isAtRest {
                lastStepTime = 0
                model.reset(toSilent: true)
            }
            return
        }
        let minStep: TimeInterval = isDictation ? (1.0 / 64.0) : (1.0 / 32.0)
        guard lastStepTime == 0 || (time - lastStepTime) >= minStep else { return }
        lastStepTime = time
        model.step(
            level: level,
            time: time,
            steady: steady,
            isMeeting: !isDictation && isMeetingRec
        )
    }
}

private struct RGBA {
    let r: Double
    let g: Double
    let b: Double
    let a: Double

    init(r: Double, g: Double, b: Double, a: Double) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    init(_ color: Color) {
        let resolved = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
        var rr: CGFloat = 0
        var gg: CGFloat = 0
        var bb: CGFloat = 0
        var aa: CGFloat = 1
        resolved.getRed(&rr, green: &gg, blue: &bb, alpha: &aa)
        self.r = Double(rr)
        self.g = Double(gg)
        self.b = Double(bb)
        self.a = Double(aa)
    }

    func mixing(toward other: RGBA, fraction: Double) -> RGBA {
        let t = min(max(fraction, 0), 1)
        return RGBA(
            r: r + (other.r - r) * t,
            g: g + (other.g - g) * t,
            b: b + (other.b - b) * t,
            a: a + (other.a - a) * t
        )
    }

    func blended(toward other: RGBA, fraction: Double, alphaScale: Double = 1.0) -> Color {
        let mixed = mixing(toward: other, fraction: fraction)
        return Color(
            .sRGB,
            red: mixed.r,
            green: mixed.g,
            blue: mixed.b,
            opacity: mixed.a * alphaScale
        )
    }
}

/// Interactive Glass Circle face: 34 pt glass circle, 21 pt recessed well, 13.75 pt track, pointer sheen.
struct GlassCircleView: View {
    let presentation: GlassCirclePresentationModel
    let coordinator: NotchCoordinator
    let appState: AppState

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var ringController = GlassCircleVoiceRingController()

    var body: some View {
        let palette = GlassPillPalette.resolve(surfaceStyle: presentation.surfaceStyle, colorScheme: colorScheme)
        let renderContent = presentation.visibleDropContent
        let dropGeometry = presentation.resolvedDropGeometry
        let placement: GlassPillMenuPlacement? = if let renderContent {
            dropGeometry.content == renderContent
                ? dropGeometry.placement
                : GlassCircleDropLayout.placement(
                    menuSize: renderContent.size,
                    centred: renderContent.isCentred,
                    lean: presentation.lean,
                    circleFrameOnScreen: presentation.circleFrameOnScreen,
                    visibleFrame: presentation.visibleFrame
                )
        } else {
            nil
        }
        let isOpen = presentation.hoverModel.isOpen && placement != nil
        let carriesSource = (renderContent?.carriesVendorMark == true) && !presentation.keepsOwnGlyph
        let scaleValue = circleLiftScale
        let pointerBias = pointerRimBiasRadians()
        let dragShadow = currentLiftShadow()

        ZStack {
            if let menuContent = renderContent, let placement {
                let dropEdge = dropGeometry.content == menuContent
                    ? dropGeometry.edge
                    : presentation.effectiveEdge(for: menuContent)
                TimelineView(.animation(paused: !presentation.hoverModel.isAnimating)) { context in
                    let frame = presentation.hoverModel.frame(
                        toward: placement,
                        at: context.date.timeIntervalSinceReferenceDate
                    )
                    GlassCircleSurfaceShell(
                        blob: isOpen || frame.blob.rise > 0.001 || frame.blob.spread > 0.001 ? frame.blob : nil,
                        style: presentation.surfaceStyle,
                        edge: dropEdge,
                        pointerLightAngleBias: pointerBias,
                        rimDetentLit: presentation.isRimDetentLit,
                        shadow: dragShadow,
                        circleScale: scaleValue,
                        sheen: currentSheenParameters(),
                        palette: palette
                    ) {
                        circleInterior(
                            palette: palette,
                            carriesSource: carriesSource
                        )
                    } menuOverlay: {
                        if let outgoing = presentation.hoverModel.outgoing, frame.outgoingOpacity > 0.001 {
                            GlassPillMenuHost(
                                blob: frame.blob,
                                opacity: frame.outgoingOpacity,
                                carriesSource: false,
                                edge: dropEdge,
                                pillHeight: GlassCircleMetrics.diameter
                            ) {
                                menuView(for: outgoing, carriedVendor: nil, edge: dropEdge)
                            }
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                        }
                        GlassPillMenuHost(
                            blob: frame.blob,
                            opacity: frame.contentOpacity,
                            carriesSource: carriesSource,
                            edge: dropEdge,
                            pillHeight: GlassCircleMetrics.diameter
                        ) {
                            menuView(for: menuContent, carriedVendor: presentation.vendor, edge: dropEdge)
                        }
                        .overlay {
                            AlwaysActiveHoverOverlay { hovering, _ in
                                presentation.hoverModel.hoverMenu(hovering)
                            }
                        }
                        .allowsHitTesting(isOpen)
                    }
                }
            } else {
                GlassCircleSurfaceShell(
                    blob: nil,
                    style: presentation.surfaceStyle,
                    edge: presentation.edge,
                    pointerLightAngleBias: pointerBias,
                    rimDetentLit: presentation.isRimDetentLit,
                    shadow: dragShadow,
                    circleScale: scaleValue,
                    sheen: currentSheenParameters(),
                    palette: palette
                ) {
                    circleInterior(
                        palette: palette,
                        carriesSource: false
                    )
                } menuOverlay: {
                    EmptyView()
                }
            }
        }
        .frame(width: GlassCircleMetrics.panelSize.width, height: GlassCircleMetrics.panelSize.height)
        .scaleEffect(presentation.resetScaleOverride ?? 1, anchor: .center)
        .opacity(circleVisibilityOpacity)
        .animation(reduceMotion ? .linear(duration: 0.14) : .spring(response: 0.26, dampingFraction: 0.70), value: presentation.isDragging)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: presentation.isPressing)
        .onChange(of: presentation.dropMode) { _, _ in
            presentation.syncHoverLifecycle(appState: appState, reduceMotion: reduceMotion)
        }
        .onAppear {
            presentation.syncHoverLifecycle(appState: appState, reduceMotion: reduceMotion)
            syncMeetingSilenceWakeMonitor()
        }
        .onChange(of: reduceMotion) { _, rm in
            presentation.hoverModel.reduceMotion = rm
        }
        .onChange(of: presentation.isMeetingRingSleepingInSilence) { _, _ in
            syncMeetingSilenceWakeMonitor()
        }
        .onDisappear {
            presentation.cancelMeetingSilenceWake()
        }
        .environment(\.glassPillPalette, palette)
    }

    private var circleVisibilityOpacity: Double {
        if let override = presentation.resetOpacityOverride {
            return override
        }
        if presentation.fullscreenIdleHidden && !presentation.hasActiveWorkOrOverlay {
            return 0
        }
        return 1
    }

    private var circleLiftScale: CGFloat {
        if presentation.isDragging { return 1.06 }
        if presentation.isPressing { return 0.97 }
        return 1.0
    }

    private func currentLiftShadow() -> (color: Color, radius: CGFloat, x: CGFloat, y: CGFloat)? {
        if presentation.isDragging {
            let maxLag: CGFloat = 4
            let speedNorm: CGFloat = 1200
            let lagX = -min(max(presentation.dragVelocity.x / speedNorm, -1), 1) * maxLag
            let lagY = min(max(presentation.dragVelocity.y / speedNorm, -1), 1) * maxLag
            return (.black.opacity(0.32), 10, lagX, 6 + lagY)
        }
        if !GlassPillSurface.usesSystemGlass {
            return (.black.opacity(0.26), 4, 0, 2)
        }
        return nil
    }

    private func pointerRimBiasRadians() -> Double {
        guard !reduceMotion, !presentation.hoverModel.reduceMotion else { return 0 }
        guard let offset = presentation.pointerOffsetFromCenterInPanel,
              presentation.pointerDistanceFromCenter <= GlassCircleMetrics.pointerProximity else {
            return 0
        }
        let targetAngle = atan2(Double(offset.y), Double(offset.x))
        // Rim baseline top-leading is around -135° (-3π/4).
        var delta = targetAngle - (-3 * Double.pi / 4)
        while delta > .pi { delta -= 2 * .pi }
        while delta < -.pi { delta += 2 * .pi }
        let proximityWeight = pow(max(0, 1 - Double(presentation.pointerDistanceFromCenter) / Double(GlassCircleMetrics.pointerProximity)), 2)
        let maxBias = Double.pi / 9 // 20°
        return min(max(delta * 0.28 * proximityWeight, -maxBias), maxBias)
    }

    private func currentSheenParameters() -> (offset: CGPoint, strength: Double)? {
        guard !reduceMotion else { return nil }
        if presentation.isDragging {
            let maxLag: CGFloat = 6.5
            let vx = min(max(Double(presentation.dragVelocity.x) / 1200, -1), 1)
            let vy = min(max(Double(presentation.dragVelocity.y) / 1200, -1), 1)
            return (CGPoint(x: -CGFloat(vx) * maxLag, y: CGFloat(vy) * maxLag), 0.24)
        }
        guard let offset = presentation.pointerOffsetFromCenterInPanel else { return nil }
        let d = presentation.pointerDistanceFromCenter
        guard d <= GlassCircleMetrics.pointerProximity else { return nil }
        let k = max(0, 1 - Double(d) / Double(GlassCircleMetrics.pointerProximity))
        let strength: Double = d <= GlassCircleMetrics.radius ? 0.28 : (0.18 * k * k)
        let dist = max(d, 0.001)
        let scale = min(6.5 / dist, 1)
        return (CGPoint(x: offset.x * scale, y: offset.y * scale), strength)
    }

    @ViewBuilder
    private func circleInterior(palette: GlassPillPalette, carriesSource: Bool) -> some View {
        let nowRef = Date.timeIntervalSinceReferenceDate
        let animate = presentation.shouldAnimateCircleClock(at: nowRef)
        let interval = presentation.circleClockInterval(at: nowRef)
        let markSourceOpacity = presentation.hoverModel.sourceOpacity(carriesSource: carriesSource)
        let inkAlpha = presentation.isInkDimmed && !presentation.hasActiveWorkOrOverlay ? 0.62 : 1.0

        ZStack {
            wellChrome(palette: palette)

            TimelineView(.animation(minimumInterval: interval, paused: !animate)) { context in
                let time = context.date.timeIntervalSinceReferenceDate
                let date = context.date
                ZStack {
                    trackLayer(time: time, palette: palette)
                        .opacity(inkAlpha)
                        .animation(reduceMotion ? .linear(duration: 0.09) : .easeOut(duration: presentation.isInkDimmed ? 0.24 : 0.09), value: presentation.isInkDimmed)

                    wellContent(date: date, time: time, palette: palette, sourceOpacity: markSourceOpacity, inkAlpha: inkAlpha)
                }
                .frame(width: GlassCircleMetrics.diameter, height: GlassCircleMetrics.diameter)
            }
        }
        .frame(width: GlassCircleMetrics.diameter, height: GlassCircleMetrics.diameter)
    }

    private func wellChrome(palette: GlassPillPalette) -> some View {
        ZStack {
            Circle()
                .fill(palette.wellFill.shadow(.inner(color: palette.wellShadow, radius: 0.75, x: 0, y: 1)))
            Circle()
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0), palette.wellRim],
                        startPoint: .center,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.5
                )
        }
        .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)
    }

    @ViewBuilder
    private func trackLayer(time: TimeInterval, palette: GlassPillPalette) -> some View {
        let isCommandListening: Bool = switch presentation.renderedState {
        case .command(.listening): true
        default: false
        }
        let isListening = NotchCoordinator.isDictationFlowState(presentation.renderedState)
            && isListeningPhase(presentation.renderedState)
        let isProcessing = isProcessingPhase(presentation.renderedState)
        let isDone = isDonePhase(presentation.renderedState)

        let isDictation = isListeningPhase(presentation.renderedState)
        let isMeetingRec: Bool = {
            if case .recording(_, let isPaused, _, _) = presentation.meetingState {
                return !isPaused
            }
            return false
        }()
        let sampleLevel = currentTickLevelSample()
        let isSteady = reduceMotion

        Canvas { graphics, size in
            ringController.stepIfNeeded(
                isDictation: isDictation,
                isMeetingRec: isMeetingRec,
                level: sampleLevel,
                time: time,
                steady: isSteady
            )
            let isRingSleeping = !isDictation && isMeetingRec && ringController.model.isSleepingInMeetingSilence
            if presentation.isMeetingRingSleepingInSilence != isRingSleeping {
                Task { @MainActor in
                    if presentation.isMeetingRingSleepingInSilence != isRingSleeping {
                        presentation.isMeetingRingSleepingInSilence = isRingSleeping
                    }
                }
            }
            let mid = CGPoint(x: size.width / 2, y: size.height / 2)

            // 0. A memory whisper landing back in the well: one ink ring,
            // under whatever else the track is showing.
            if !reduceMotion,
               let absorbedAt = presentation.whisperAbsorbedAt,
               let r = GlassCircleSwirlEngine.whisperAbsorbRipple(elapsed: time - absorbedAt) {
                let circle = Path(ellipseIn: CGRect(x: mid.x - r.radius, y: mid.y - r.radius, width: r.radius * 2, height: r.radius * 2))
                graphics.stroke(circle, with: .color(palette.ink.opacity(r.alpha)), lineWidth: r.lineWidth)
            }

            // 1. Download progress arc
            if let dl = presentation.modelDownloadState {
                let trackPath = Path(ellipseIn: CGRect(
                    x: mid.x - GlassCircleMetrics.trackRadius,
                    y: mid.y - GlassCircleMetrics.trackRadius,
                    width: GlassCircleMetrics.trackRadius * 2,
                    height: GlassCircleMetrics.trackRadius * 2
                ))
                graphics.stroke(trackPath, with: .color(palette.progressTrack), lineWidth: 2)
                if let p = dl.progress {
                    var arc = Path()
                    arc.addArc(
                        center: mid,
                        radius: GlassCircleMetrics.trackRadius,
                        startAngle: .radians(-Double.pi / 2),
                        endAngle: .radians(-Double.pi / 2 + 2 * Double.pi * min(max(p, 0.02), 1)),
                        clockwise: false
                    )
                    graphics.stroke(arc, with: .color(palette.progressFill), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                } else {
                    let spin = reduceMotion ? 0 : (time.truncatingRemainder(dividingBy: 1.2) / 1.2) * 2 * Double.pi
                    let start = -Double.pi / 2 + spin
                    var arc = Path()
                    arc.addArc(
                        center: mid,
                        radius: GlassCircleMetrics.trackRadius,
                        startAngle: .radians(start),
                        endAngle: .radians(start + 0.17 * 2 * Double.pi),
                        clockwise: false
                    )
                    graphics.stroke(arc, with: .color(palette.progressFill), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                }
                return
            }

            // 2. Command agent thinking 17% arc
            if case .command(.thinking) = presentation.renderedState {
                let cmdColor = originalModeAccentColor(for: "command")
                let spin = reduceMotion ? 0 : (time.truncatingRemainder(dividingBy: 0.8) / 0.8) * 2 * Double.pi
                let start = -Double.pi / 2 + spin
                var arc = Path()
                arc.addArc(
                    center: mid,
                    radius: GlassCircleMetrics.trackRadius,
                    startAngle: .radians(start),
                    endAngle: .radians(start + 0.17 * 2 * Double.pi),
                    clockwise: false
                )
                graphics.stroke(arc, with: .color(cmdColor), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                return
            }

            // 3. Done / Saved ripples
            if isDone, let doneAt = presentation.dictationDoneAt {
                if !reduceMotion, let r = GlassCircleSwirlEngine.ripple(
                    elapsed: time - doneAt,
                    duration: 0.42,
                    startAlpha: 0.35,
                    lineWidth: 1.5,
                    isEmerald: false
                ) {
                    let circle = Path(ellipseIn: CGRect(x: mid.x - r.radius, y: mid.y - r.radius, width: r.radius * 2, height: r.radius * 2))
                    graphics.stroke(circle, with: .color(palette.ink.opacity(r.alpha)), lineWidth: r.lineWidth)
                }
                return
            }

            if case .saved(_, let wordCount, _) = presentation.meetingState,
               !NotchCoordinator.isDictationFlowState(presentation.renderedState),
               wordCount > 0,
               let savedAt = presentation.meetingSavedAt,
               !reduceMotion,
               let r = GlassCircleSwirlEngine.ripple(
                   elapsed: time - savedAt,
                   duration: 0.55,
                   startAlpha: 0.55,
                   lineWidth: 1.5,
                   isEmerald: true
               ) {
                let circle = Path(ellipseIn: CGRect(x: mid.x - r.radius, y: mid.y - r.radius, width: r.radius * 2, height: r.radius * 2))
                graphics.stroke(circle, with: .color(GlassPillMeetingColors.savedEmerald.opacity(r.alpha)), lineWidth: r.lineWidth)
                return
            }

            // 4. Dictation active or processing collapse
            if isListening || isProcessing {
                if presentation.isLocked {
                    let latchElapsed = presentation.latchChangedAt.map { max(0, time - $0) } ?? 1
                    let trimEnd = reduceMotion ? 1.0 : min(1.0, latchElapsed / 0.32)
                    var latchPath = Path()
                    latchPath.addArc(
                        center: mid,
                        radius: GlassCircleMetrics.trackRadius,
                        startAngle: .radians(-Double.pi / 2),
                        endAngle: .radians(-Double.pi / 2 + 2 * Double.pi * trimEnd),
                        clockwise: false
                    )
                    graphics.stroke(latchPath, with: .color(palette.ink.opacity(0.22)), lineWidth: 1)
                } else if let latchAt = presentation.latchChangedAt, !presentation.latchTargetLocked {
                    let progress = max(0, 1 - (time - latchAt) / 0.20)
                    if progress > 0.001 && !reduceMotion {
                        var latchPath = Path()
                        latchPath.addArc(
                            center: mid,
                            radius: GlassCircleMetrics.trackRadius,
                            startAngle: .radians(-Double.pi / 2),
                            endAngle: .radians(-Double.pi / 2 + 2 * Double.pi * progress),
                            clockwise: false
                        )
                        graphics.stroke(latchPath, with: .color(palette.ink.opacity(0.22)), lineWidth: 1)
                    }
                }

                let collapse: Double = if isProcessing, let pAt = presentation.processingChangedAt {
                    reduceMotion ? 1.0 : min(max((time - pAt) / 0.22, 0), 1)
                } else {
                    0
                }
                if collapse < 0.999 {
                    let accent: Color = isCommandListening
                        ? originalModeAccentColor(for: "command")
                        : presentation.vendor.accent(for: palette)
                    drawVoiceTicks(
                        in: &graphics,
                        mid: mid,
                        palette: palette,
                        tipAccent: accent,
                        collapse: collapse,
                        revealPerTick: { _ in 1.0 }
                    )
                }
                return
            }

            // 5. Meeting lifecycle track
            if let meetingState = presentation.meetingState {
                switch meetingState {
                case .starting:
                    break
                case .recording(_, let isPaused, let healthWarning, _):
                    if let ignitedAt = presentation.meetingIgnitionAt, !reduceMotion {
                        let t = time - ignitedAt
                        if let ribbon = GlassCircleSwirlEngine.ignitionRibbon(elapsed: t) {
                            drawArc(ribbon, in: &graphics, mid: mid, color: GlassPillMeetingColors.crimson)
                        }
                        if let collapseRing = GlassCircleSwirlEngine.ignitionCollapseRing(elapsed: t) {
                            drawArc(collapseRing, in: &graphics, mid: mid, color: GlassPillMeetingColors.crimson)
                        }
                        if t >= GlassCircleSwirlEngine.ignitionTickBloomStart {
                            drawMeetingTicks(
                                in: &graphics,
                                mid: mid,
                                palette: palette,
                                isPaused: isPaused,
                                hasWarning: healthWarning != nil,
                                revealPerTick: { idx in
                                    GlassCircleSwirlEngine.ignitionTickReveal(index: idx, elapsed: t)
                                }
                            )
                        }
                    } else {
                        drawMeetingTicks(
                            in: &graphics,
                            mid: mid,
                            palette: palette,
                            isPaused: isPaused,
                            hasWarning: healthWarning != nil,
                            revealPerTick: { _ in 1.0 }
                        )
                    }

                case .saving:
                    if let wrapAt = presentation.meetingWrapUpAt, !reduceMotion {
                        let t = time - wrapAt
                        if t < GlassCircleSwirlEngine.wrapUpTicksDuration {
                            drawMeetingTicks(
                                in: &graphics,
                                mid: mid,
                                palette: palette,
                                isPaused: false,
                                hasWarning: false,
                                revealPerTick: { idx in
                                    GlassCircleSwirlEngine.wrapUpTickVisibility(index: idx, elapsed: t)
                                }
                            )
                        }
                        if let ring = GlassCircleSwirlEngine.wrapUpExpandingRing(elapsed: t) {
                            drawArc(ring, in: &graphics, mid: mid, color: GlassPillMeetingColors.crimson)
                        }
                        if let unspool = GlassCircleSwirlEngine.wrapUpUnspoolRibbon(elapsed: t) {
                            drawArc(unspool, in: &graphics, mid: mid, color: GlassPillMeetingColors.crimson)
                        }
                    }
                case .saved, .error:
                    if let healthError = healthWarningColorIfNeeded(meetingState, palette: palette) {
                        drawRestingTrackDots(in: &graphics, mid: mid, color: healthError)
                    }
                }
            }
        }
        .frame(width: GlassCircleMetrics.diameter, height: GlassCircleMetrics.diameter)
    }

    private func healthWarningColorIfNeeded(_ meetingState: GlassPillMeetingState, palette: GlassPillPalette) -> Color? {
        if case .error = meetingState { return palette.warning }
        return nil
    }

    private func drawRestingTrackDots(in graphics: inout GraphicsContext, mid: CGPoint, color: Color) {
        for index in 0..<GlassCircleVoiceRingModel.tickCount {
            let a = GlassCircleVoiceRingModel.angle(for: index)
            let p = CGPoint(
                x: mid.x + CGFloat(cos(a)) * GlassCircleMetrics.trackRadius,
                y: mid.y + CGFloat(sin(a)) * GlassCircleMetrics.trackRadius
            )
            let r = GlassCircleMetrics.tickMinLength / 2
            graphics.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)), with: .color(color))
        }
    }

    private func drawMeetingTicks(
        in graphics: inout GraphicsContext,
        mid: CGPoint,
        palette: GlassPillPalette,
        isPaused: Bool,
        hasWarning: Bool,
        revealPerTick: (Int) -> Double
    ) {
        if isPaused {
            for index in 0..<GlassCircleVoiceRingModel.tickCount {
                let vis = revealPerTick(index)
                guard vis > 0.002 else { continue }
                let a = GlassCircleVoiceRingModel.angle(for: index)
                let p = CGPoint(
                    x: mid.x + CGFloat(cos(a)) * GlassCircleMetrics.trackRadius,
                    y: mid.y + CGFloat(sin(a)) * GlassCircleMetrics.trackRadius
                )
                let r = GlassCircleMetrics.tickMinLength / 2 * CGFloat(vis)
                graphics.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)), with: .color(palette.restingBar(opacity: 0.34 * vis)))
            }
            return
        }
        let meter = appState.meetingRecorderManager?.liveAudioMeter
        let mic = Double(meter?.micLevel ?? 0)
        let sys = Double(meter?.systemLevel ?? 0)
        // A live warning keeps the ticks moving and only tints their tips
        // amber: still recording, one side needs a look.
        let accent: Color = if hasWarning {
            palette.warning
        } else if sys > mic && sys > 0.02 {
            GlassPillMeetingColors.systemAccent
        } else {
            GlassPillMeetingColors.micAccent
        }
        drawVoiceTicks(
            in: &graphics,
            mid: mid,
            palette: palette,
            tipAccent: accent,
            restingAccentMix: hasWarning ? 0.38 : 0,
            collapse: 0,
            revealPerTick: revealPerTick
        )
    }

    private func drawVoiceTicks(
        in graphics: inout GraphicsContext,
        mid: CGPoint,
        palette: GlassPillPalette,
        tipAccent: Color,
        restingAccentMix: Double = 0,
        collapse: Double,
        revealPerTick: (Int) -> Double
    ) {
        let width = GlassCircleMetrics.tickWidth
        let restBaseRGBA = RGBA(palette.restingBar(opacity: 0.34))
        let restRGBA = restingAccentMix > 0
            ? restBaseRGBA.mixing(toward: RGBA(tipAccent), fraction: restingAccentMix)
            : restBaseRGBA
        let barRGBA = RGBA(palette.bar)
        let ring = ringController.model
        for index in 0..<GlassCircleVoiceRingModel.tickCount {
            let vis = revealPerTick(index)
            guard vis > 0.002 else { continue }
            let length = ring.lengths[index]
            let geom = GlassCircleVoiceRingModel.collapsedGeometry(
                index: index,
                length: length,
                collapse: collapse
            )
            let reach = GlassCircleVoiceRingModel.reachRatio(for: geom.length)
            let quarter = min(reach / 0.25, 1.0)
            let opacity = geom.opacity * vis
            guard opacity > 0.002 else { continue }

            let baseColor = restRGBA.blended(toward: barRGBA, fraction: quarter, alphaScale: opacity)
            let tint = collapse < 0.01 ? ring.tintAmounts[index] : 0
            let drawLength = geom.length * CGFloat(vis)

            var ctx = graphics
            ctx.translateBy(x: mid.x + geom.center.x, y: mid.y + geom.center.y)
            ctx.rotate(by: .radians(geom.angle))
            let tickRect = CGRect(
                x: -drawLength / 2,
                y: -width / 2,
                width: drawLength,
                height: width
            )
            let shape = Path(roundedRect: tickRect, cornerRadius: width / 2)
            ctx.fill(shape, with: .color(baseColor))
            if tint > 0.01 && drawLength > width {
                // Outer 2 pt tip tint in maker/speaker color.
                let innerWidth = max(0, drawLength - 2)
                let grad = GraphicsContext.Shading.linearGradient(
                    Gradient(stops: [
                        .init(color: tipAccent.opacity(0), location: min(max(innerWidth / drawLength, 0), 1)),
                        .init(color: tipAccent.opacity(tint * opacity), location: 1),
                    ]),
                    startPoint: CGPoint(x: tickRect.minX, y: 0),
                    endPoint: CGPoint(x: tickRect.maxX, y: 0)
                )
                ctx.fill(shape, with: grad)
            }
        }
    }

    private func drawArc(
        _ arc: GlassCircleSwirlEngine.RibbonArc,
        in graphics: inout GraphicsContext,
        mid: CGPoint,
        color: Color
    ) {
        guard arc.length > 0.002 else { return }
        if arc.length >= 2 * .pi - 0.002 {
            let p = Path(ellipseIn: CGRect(
                x: mid.x - arc.radius,
                y: mid.y - arc.radius,
                width: arc.radius * 2,
                height: arc.radius * 2
            ))
            graphics.stroke(p, with: .color(color.opacity(arc.headAlpha)), lineWidth: arc.lineWidth)
            return
        }
        let segments = 32
        let tail = arc.headAngle - arc.length
        for s in 0..<segments {
            let t0 = Double(s) / Double(segments)
            let t1 = Double(s + 1) / Double(segments)
            let a0 = tail + arc.length * t0
            let a1 = tail + arc.length * t1
            var p = Path()
            p.addArc(center: mid, radius: arc.radius, startAngle: .radians(a0), endAngle: .radians(a1), clockwise: false)
            let alpha = arc.tailAlpha + (arc.headAlpha - arc.tailAlpha) * ((t0 + t1) / 2)
            graphics.stroke(p, with: .color(color.opacity(alpha)), style: StrokeStyle(lineWidth: arc.lineWidth, lineCap: .round))
        }
        if arc.headBloomRadius > 0 {
            let hx = mid.x + cos(arc.headAngle) * arc.radius
            let hy = mid.y + sin(arc.headAngle) * arc.radius
            let bloom = Path(ellipseIn: CGRect(
                x: hx - Double(arc.headBloomRadius),
                y: hy - Double(arc.headBloomRadius),
                width: Double(arc.headBloomRadius) * 2,
                height: Double(arc.headBloomRadius) * 2
            ))
            graphics.fill(bloom, with: .color(color.opacity(0.6)))
        }
    }

    @ViewBuilder
    private func wellContent(
        date: Date,
        time: TimeInterval,
        palette: GlassPillPalette,
        sourceOpacity: CGFloat,
        inkAlpha: Double
    ) -> some View {
        if case .error = presentation.renderedState {
            GlassPillHazard()
                .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)
        } else if case .command(.thinking) = presentation.renderedState {
            Image(systemName: GlassPillStateSlot.Glyph.command.symbolName)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(palette.symbol)
                .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)
        } else if isProcessingPhase(presentation.renderedState) {
            let elapsed = presentation.processingChangedAt.map { max(0, time - $0) } ?? 0
            let gather = GlassPillProcessingMark.gather(
                from: presentation.processingFromGather,
                working: true,
                elapsed: elapsed,
                reduceMotion: reduceMotion
            )
            let angle = GlassPillProcessingMark.angle(time: time, reduceMotion: reduceMotion)
            let frame = GlassPillProcessingMark.frame(gather: gather, angle: angle, steady: reduceMotion)
            GlassPillDiscMark.draw(vendor: presentation.vendor, frame: frame, ink: palette.ink)
                .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)
        } else if isDonePhase(presentation.renderedState) {
            let doneElapsed = presentation.dictationDoneAt.map { max(0, time - $0) } ?? 0
            dictationDoneWellView(elapsed: doneElapsed, palette: palette)
        } else if presentation.isDictatingDuringMeeting {
            let frame = GlassPillProcessingMark.frame(gather: 1, angle: 0, steady: true)
            dictationOverMeetingWellView(frame: frame, palette: palette)
        } else if let meetingState = presentation.meetingState {
            meetingWellView(meetingState: meetingState, time: time, palette: palette)
        } else if presentation.meetingPhase == .detecting {
            detectedMeetingWellView(time: time, palette: palette)
        } else {
            let gather = presentation.currentMarkGather(at: date, reduceMotion: reduceMotion)
            GlassCircleWellMarkSurface(
                vendor: presentation.vendor,
                gather: gather,
                chaseAngle: nil,
                steady: reduceMotion,
                liftScale: 1.0,
                palette: palette
            )
            .opacity(sourceOpacity * inkAlpha)
            .animation(
                reduceMotion
                    ? .linear(duration: 0.09)
                    : .easeOut(duration: presentation.isInkDimmed ? 0.24 : 0.09),
                value: presentation.isInkDimmed
            )
        }
    }

    @ViewBuilder
    private func dictationDoneWellView(elapsed: TimeInterval, palette: GlassPillPalette) -> some View {
        let tuck = min(max(elapsed / 0.20, 0), 1)
        let checkTrim = reduceMotion ? 1.0 : min(1.0, GlassCircleSwirlEngine.springUnitStep(elapsed: max(0, elapsed - 0.04), response: 0.38, damping: 0.78))
        let exitStart = 0.80
        let spiralOut = elapsed > exitStart
            ? GlassPillProcessingMark.gather(from: 0, working: true, elapsed: elapsed - exitStart, reduceMotion: reduceMotion, duration: 0.26)
            : 0
        ZStack {
            if tuck < 0.99 && elapsed < 0.20 {
                let frame = GlassPillProcessingMark.frame(gather: 1 - tuck, angle: 0, steady: reduceMotion)
                GlassPillDiscMark.draw(vendor: presentation.vendor, frame: frame, ink: palette.ink)
            } else if spiralOut > 0.01 {
                let frame = GlassPillProcessingMark.frame(gather: spiralOut, angle: 0, steady: reduceMotion)
                GlassPillDiscMark.draw(vendor: presentation.vendor, frame: frame, ink: palette.ink)
            }
            if spiralOut < 0.85 {
                MeetingSavedCheckmarkShape()
                    .trim(from: 0, to: CGFloat(checkTrim))
                    .stroke(
                        palette.ink.opacity(0.92 * (1 - spiralOut)),
                        style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                    )
                    .frame(width: 11, height: 11)
            }
        }
        .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)
    }

    private func dictationOverMeetingWellView(frame: GlassPillProcessingMark.Frame, palette: GlassPillPalette) -> some View {
        Canvas { graphics, size in
            let mid = CGPoint(x: size.width / 2, y: size.height / 2)
            for (index, dot) in frame.dots.enumerated() where dot.opacity > 0.002 {
                let color: Color = index == 0 ? GlassPillMeetingColors.crimson : palette.ink.opacity(dot.opacity)
                let rect = CGRect(
                    x: mid.x + dot.centre.x - dot.radius,
                    y: mid.y + dot.centre.y - dot.radius,
                    width: dot.radius * 2,
                    height: dot.radius * 2
                )
                graphics.fill(Path(ellipseIn: rect), with: .color(color))
            }
        }
        .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)
    }

    private func detectedMeetingWellView(time: TimeInterval, palette: GlassPillPalette) -> some View {
        // Half speed (2.4 s turn) & half contrast (head 0.85, tail 0.30), hollow crimson center ring (1 pt).
        let angle = reduceMotion ? 0 : (time.truncatingRemainder(dividingBy: 2.4) / 2.4) * 2 * Double.pi
        let dots = GlassPillProcessingMark.resonantDots(scale: GlassPillProcessingMark.scale)
        return Canvas { graphics, size in
            let mid = CGPoint(x: size.width / 2, y: size.height / 2)
            let phase = angle / (2 * Double.pi)
            for (idx, dot) in dots.enumerated() {
                if idx == 0 {
                    let r = GlassCircleSwirlEngine.rho0
                    let rect = CGRect(x: mid.x - r, y: mid.y - r, width: r * 2, height: r * 2)
                    graphics.stroke(Path(ellipseIn: rect), with: .color(GlassPillMeetingColors.crimson), lineWidth: 1)
                } else {
                    let k = idx - 1
                    let lag = phase - Double(k) / 6.0
                    let behind = lag - lag.rounded(.down)
                    let opacity = reduceMotion ? 0.65 : (0.30 + (0.85 - 0.30) * pow(1 - behind, 2.2))
                    let rect = CGRect(
                        x: mid.x + dot.centre.x - dot.radius,
                        y: mid.y + dot.centre.y - dot.radius,
                        width: dot.radius * 2,
                        height: dot.radius * 2
                    )
                    graphics.fill(Path(ellipseIn: rect), with: .color(palette.ink.opacity(opacity)))
                }
            }
        }
        .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)
    }

    @ViewBuilder
    private func meetingWellView(
        meetingState: GlassPillMeetingState,
        time: TimeInterval,
        palette: GlassPillPalette
    ) -> some View {
        switch meetingState {
        case .starting:
            let elapsed = presentation.meetingStartingAt.map { max(0, time - $0) } ?? 0
            let dots = GlassCircleSwirlEngine.startingDotPoints(elapsed: reduceMotion ? 0 : elapsed)
            let centerAlpha = GlassCircleSwirlEngine.startingCenterOpacity(elapsed: elapsed, reduceMotion: reduceMotion)
            Canvas { graphics, size in
                let mid = CGPoint(x: size.width / 2, y: size.height / 2)
                for dot in dots {
                    let rect = CGRect(
                        x: mid.x + dot.center.x - dot.radius,
                        y: mid.y + dot.center.y - dot.radius,
                        width: dot.radius * 2,
                        height: dot.radius * 2
                    )
                    graphics.fill(Path(ellipseIn: rect), with: .color(palette.ink.opacity(dot.opacity)))
                }
                let r0 = CGFloat(GlassCircleSwirlEngine.rho0)
                graphics.fill(
                    Path(ellipseIn: CGRect(x: mid.x - r0, y: mid.y - r0, width: r0 * 2, height: r0 * 2)),
                    with: .color(GlassPillMeetingColors.crimson.opacity(centerAlpha))
                )
            }
            .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)

        case .recording(_, let isPaused, _, _):
            if isPaused {
                GlassPillPauseGlyph(color: palette.ink.opacity(0.76))
                    .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)
            } else if let pulseAt = presentation.dictationPulseIntoMeetingAt, !reduceMotion, (time - pulseAt) < 0.20 {
                // Spec §3.4: 6 dots pulse once (180 ms) & tuck back into the crimson dot swelling to 8 pt.
                let t = min(max((time - pulseAt) / 0.18, 0), 1)
                let frame = GlassPillProcessingMark.frame(gather: 1 - t, angle: 0, steady: false)
                Canvas { graphics, size in
                    let mid = CGPoint(x: size.width / 2, y: size.height / 2)
                    for (idx, dot) in frame.dots.enumerated() where idx > 0 {
                        let rect = CGRect(
                            x: mid.x + dot.centre.x - dot.radius,
                            y: mid.y + dot.centre.y - dot.radius,
                            width: dot.radius * 2,
                            height: dot.radius * 2
                        )
                        graphics.fill(Path(ellipseIn: rect), with: .color(palette.ink.opacity(dot.opacity * (1 - t))))
                    }
                    let coreR = CGFloat(GlassCircleSwirlEngine.rho0 + (GlassCircleSwirlEngine.rhoRec - GlassCircleSwirlEngine.rho0) * t)
                    graphics.fill(
                        Path(ellipseIn: CGRect(x: mid.x - coreR, y: mid.y - coreR, width: coreR * 2, height: coreR * 2)),
                        with: .color(GlassPillMeetingColors.crimson)
                    )
                }
                .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)
            } else if let ignitedAt = presentation.meetingIgnitionAt, !reduceMotion, (time - ignitedAt) < 1.15 {
                let t = max(0, time - ignitedAt)
                let rings = GlassCircleSwirlEngine.ignitionDotRings(
                    elapsed: t,
                    theta0: presentation.meetingIgnitedTheta0,
                    omega0: presentation.meetingIgnitedOmega0
                )
                let core = GlassCircleSwirlEngine.ignitionCoreState(
                    elapsed: t,
                    startedFromStarting: presentation.meetingIgnitedFromStarting
                )
                ZStack {
                    Canvas { graphics, size in
                        let mid = CGPoint(x: size.width / 2, y: size.height / 2)
                        for ghost in rings.ghosts {
                            for dot in ghost.dots {
                                drawBlendedDot(dot, at: mid, in: &graphics, ink: palette.ink)
                            }
                        }
                        for dot in rings.primary {
                            drawBlendedDot(dot, at: mid, in: &graphics, ink: palette.ink)
                        }
                    }
                    let coreColor = blendedColor(palette.ink, to: GlassPillMeetingColors.crimson, fraction: core.crimsonMix)
                    Circle()
                        .fill(coreColor)
                        .frame(width: core.radius * 2, height: core.radius * 2)
                        .shadow(color: GlassPillMeetingColors.crimson.opacity(0.45 * core.glowOpacity), radius: 3)
                }
                .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)
            } else {
                Circle()
                    .fill(GlassPillMeetingColors.crimson)
                    .frame(width: 8, height: 8)
                    .shadow(color: GlassPillMeetingColors.crimson.opacity(0.45), radius: 3)
                    .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)
            }

        case .saving:
            let elapsed = presentation.meetingWrapUpAt.map { max(0, time - $0) } ?? 0.5
            let core = GlassCircleSwirlEngine.wrapUpCoreState(elapsed: reduceMotion ? 1.0 : elapsed)
            let dotsGather: Double = if reduceMotion {
                1.0
            } else if elapsed < GlassCircleSwirlEngine.wrapUpDotsOutStart {
                0
            } else {
                GlassPillProcessingMark.gather(
                    from: 0,
                    working: true,
                    elapsed: elapsed - GlassCircleSwirlEngine.wrapUpDotsOutStart,
                    reduceMotion: false,
                    duration: GlassCircleSwirlEngine.wrapUpDotsOutDuration
                )
            }
            let angle = GlassPillProcessingMark.angle(time: time, reduceMotion: reduceMotion)
            let frame = GlassPillProcessingMark.frame(gather: dotsGather, angle: angle, steady: reduceMotion)
            Canvas { graphics, size in
                let mid = CGPoint(x: size.width / 2, y: size.height / 2)
                for (index, dot) in frame.dots.enumerated() where index > 0 && dot.opacity > 0.002 {
                    let rect = CGRect(
                        x: mid.x + dot.centre.x - dot.radius,
                        y: mid.y + dot.centre.y - dot.radius,
                        width: dot.radius * 2,
                        height: dot.radius * 2
                    )
                    graphics.fill(Path(ellipseIn: rect), with: .color(palette.ink.opacity(dot.opacity)))
                }
                let coreColor = blendedColor(palette.ink, to: GlassPillMeetingColors.crimson, fraction: core.crimsonMix)
                let rect = CGRect(x: mid.x - core.radius, y: mid.y - core.radius, width: core.radius * 2, height: core.radius * 2)
                graphics.fill(Path(ellipseIn: rect), with: .color(coreColor))
            }
            .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)

        case .saved(_, let wordCount, _):
            let elapsed = presentation.meetingSavedAt.map { max(0, time - $0) } ?? 0.5
            let tuck = reduceMotion ? 1.0 : min(max(elapsed / 0.20, 0), 1)
            let checkProgress = reduceMotion ? 1.0 : min(1.0, GlassCircleSwirlEngine.springUnitStep(elapsed: elapsed, response: 0.38, damping: 0.78))
            ZStack {
                if tuck < 0.99 && elapsed < 0.20 {
                    let frame = GlassPillProcessingMark.frame(gather: 1 - tuck, angle: 0, steady: reduceMotion)
                    GlassPillDiscMark.draw(vendor: presentation.vendor, frame: frame, ink: palette.ink)
                }
                if wordCount > 0 {
                    MeetingSavedCheckmarkShape()
                        .trim(from: 0, to: CGFloat(checkProgress))
                        .stroke(
                            palette.ink.opacity(0.92),
                            style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                        )
                        .frame(width: 11, height: 11)
                } else {
                    Image(systemName: "minus")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(palette.detail)
                }
            }
            .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)

        case .error:
            Circle()
                .fill(GlassPillMeetingColors.crimson)
                .frame(width: 8, height: 8)
                .shadow(color: GlassPillMeetingColors.crimson.opacity(0.45), radius: 3)
                .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)
        }
    }

    private func drawBlendedDot(
        _ dot: GlassCircleSwirlEngine.DotPoint,
        at mid: CGPoint,
        in graphics: inout GraphicsContext,
        ink: Color
    ) {
        let color = blendedColor(ink, to: GlassPillMeetingColors.crimson, fraction: dot.crimsonMix)
        let rect = CGRect(
            x: mid.x + dot.center.x - dot.radius,
            y: mid.y + dot.center.y - dot.radius,
            width: dot.radius * 2,
            height: dot.radius * 2
        )
        graphics.fill(Path(ellipseIn: rect), with: .color(color.opacity(dot.opacity)))
    }

    private func blendedColor(_ from: Color, to: Color, fraction: Double) -> Color {
        guard fraction > 0.001 else { return from }
        guard fraction < 0.999 else { return to }
        return RGBA(from).blended(toward: RGBA(to), fraction: fraction)
    }

    // MARK: - Active Drop Actions

    private func menuView(
        for content: GlassCircleMenuContent,
        carriedVendor: SpeechModelVendor?,
        edge dropEdge: GlassPillGooShape.DropEdge
    ) -> some View {
        GlassCircleMenuView(
            content: content,
            edge: dropEdge,
            lean: presentation.lean,
            carriedVendor: carriedVendor,
            liveAudioMeter: appState.meetingRecorderManager?.liveAudioMeter,
            onPickModel: { option in
                if GlassPillMenuProvider.pickModel(appState: appState, option: option) {
                    presentation.dropMode = .none
                    if coordinator.activeModelStatus != nil {
                        presentation.isFixDropSuppressed = false
                        presentation.syncHoverLifecycle(appState: appState, reduceMotion: reduceMotion)
                    } else {
                        presentation.isHoverDropRequested = false
                        presentation.clearResolvedDrop()
                        presentation.hoverModel.close()
                    }
                }
            },
            onPickMic: { option in
                let options: [MicSwitcherOption]
                switch content {
                case .mics(let o, _, _, _): options = o
                case .meetingMics(let o, _): options = o
                default: return
                }
                let result = GlassPillMenuProvider.pickMic(
                    appState: appState,
                    coordinator: coordinator,
                    option: option,
                    options: options,
                    meetingState: presentation.meetingState,
                    state: presentation.renderedState,
                    requireSwitcherHookForDictation: false
                )
                guard result.accepted else { return }
                if !option.isSelected && (presentation.meetingState == nil || NotchCoordinator.isDictationFlowState(presentation.renderedState)) {
                    presentation.pendingMicName = result.pendingName
                }
                presentation.dropMode = .none
                presentation.isHoverDropRequested = false
                presentation.clearResolvedDrop()
                presentation.hoverModel.close()
            },
            onOpenModels: {
                presentation.dropMode = .models
                presentation.syncHoverLifecycle(appState: appState, reduceMotion: reduceMotion)
            },
            onOpenMics: {
                presentation.dropMode = .mics
                presentation.syncHoverLifecycle(appState: appState, reduceMotion: reduceMotion)
            },
            onStartMeeting: {
                presentation.dropMode = .none
                presentation.isHoverDropRequested = false
                presentation.clearResolvedDrop()
                presentation.hoverModel.unpinAndClose()
                Task { @MainActor in await appState.startMeetingRecording(startOrigin: .quickStart) }
            },
            onSwitchToPill: {
                presentation.dropMode = .none
                presentation.isHoverDropRequested = false
                presentation.clearResolvedDrop()
                presentation.hoverModel.unpinAndClose(immediately: true)
                appState.settingsManager.glassCircleEnabled = false
                AnalyticsManager.shared.syncLabsTelemetryProperties()
            },
            onMeetingAction: { action in
                if action != .flag {
                    presentation.dropMode = .none
                    presentation.isHoverDropRequested = false
                    presentation.clearResolvedDrop()
                    presentation.hoverModel.unpinAndClose()
                }
                GlassPillMenuProvider.performMeetingQuickAction(appState: appState, action: action)
            },
            onOpenMeetingMics: {
                presentation.dropMode = .meetingMics
                presentation.syncHoverLifecycle(appState: appState, reduceMotion: reduceMotion)
            },
            onCancelStartingMeeting: {
                presentation.clearResolvedDrop()
                presentation.hoverModel.close()
                Task { @MainActor in await appState.stopMeetingRecording() }
            },
            onOpenSavedMeeting: {
                presentation.clearResolvedDrop()
                presentation.hoverModel.close()
                appState.openActiveMeetingInMainWindow()
            },
            onFix: { solution in
                GlassPillMenuProvider.performFix(
                    appState: appState,
                    coordinator: coordinator,
                    solution: solution,
                    state: presentation.renderedState,
                    meetingState: presentation.meetingState
                )
            },
            onDismissIssue: {
                presentation.hoverModel.close()
                if presentation.meetingPhase == .detecting && !NotchCoordinator.isDictationFlowState(presentation.renderedState) {
                    appState.dismissDetectedMeetingFromIndicator()
                } else {
                    GlassPillMenuProvider.dismissIssue(
                        appState: appState,
                        coordinator: coordinator,
                        state: presentation.renderedState,
                        meetingState: presentation.meetingState
                    )
                }
            },
            onWhisperAction: { action in
                guard case .whisper(let whisper) = content else { return }
                coordinator.triggerLearningPromptAction(action.promptAction, for: whisper.whisper.promptID)
            }
        )
    }

    // MARK: - Voice Ring Sampling & Meeting Silence Wake

    private func currentTickLevelSample() -> Double {
        if isListeningPhase(presentation.renderedState) {
            return Double(coordinator.audioLevel)
        }
        if case .recording(_, let isPaused, _, _) = presentation.meetingState,
           !isPaused,
           let meter = appState.meetingRecorderManager?.liveAudioMeter {
            return max(Double(meter.micLevel), Double(meter.systemLevel))
        }
        return 0
    }

    private func syncMeetingSilenceWakeMonitor() {
        guard presentation.isMeetingRingSleepingInSilence,
              let meter = appState.meetingRecorderManager?.liveAudioMeter else {
            presentation.cancelMeetingSilenceWake()
            return
        }
        presentation.armMeetingSilenceWake(meter: meter)
    }

    private func isListeningPhase(_ state: NotchOverlayState) -> Bool {
        switch state {
        case .recording, .command(.listening):
            return true
        default:
            return false
        }
    }

    private func isProcessingPhase(_ state: NotchOverlayState) -> Bool {
        if case .processing = state { return true }
        return false
    }

    private func isDonePhase(_ state: NotchOverlayState) -> Bool {
        switch state {
        case .done, .command(.result): return true
        default: return false
        }
    }
}

/// Hosts the 34 × 34 circle interior, fused liquid glass surface, pointer sheen, rim detent & drop overlay.
private struct GlassCircleSurfaceShell<Interior: View, MenuOverlay: View>: View {
    let blob: GlassPillBlob?
    let style: GlassPillSurfaceStyle
    let edge: GlassPillGooShape.DropEdge
    let pointerLightAngleBias: Double
    let rimDetentLit: Bool
    let shadow: (color: Color, radius: CGFloat, x: CGFloat, y: CGFloat)?
    let circleScale: CGFloat
    let sheen: (offset: CGPoint, strength: Double)?
    let palette: GlassPillPalette
    @ViewBuilder let interior: () -> Interior
    @ViewBuilder let menuOverlay: () -> MenuOverlay

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let shadow {
                Circle()
                    .fill(Color.black.opacity(0.01))
                    .frame(width: GlassCircleMetrics.diameter, height: GlassCircleMetrics.diameter)
                    .scaleEffect(circleScale, anchor: .center)
                    .shadow(color: shadow.color, radius: shadow.radius, x: shadow.x, y: shadow.y)
                    .position(GlassCircleMetrics.circleCenterInPanel)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            ZStack {
                interior()
                    .frame(width: GlassCircleMetrics.diameter, height: GlassCircleMetrics.diameter)
            }
            .frame(width: GlassCircleMetrics.diameter, height: GlassCircleMetrics.diameter)
            .background {
                GlassPillSurface(
                    cornerRadius: GlassCircleMetrics.radius,
                    blob: blob,
                    style: style,
                    margins: .circle,
                    edge: edge,
                    pointerLightAngleBias: pointerLightAngleBias
                )
            }
            .overlay {
                if let sheen, sheen.strength > 0.001 {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    Color.white.opacity(sheen.strength),
                                    Color.white.opacity(0),
                                ],
                                center: UnitPoint(
                                    x: 0.5 + Double(sheen.offset.x / GlassCircleMetrics.diameter),
                                    y: 0.5 + Double(sheen.offset.y / GlassCircleMetrics.diameter)
                                ),
                                startRadius: 0,
                                endRadius: 13
                            )
                        )
                        .blendMode(.plusLighter)
                        .clipShape(Circle())
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if rimDetentLit {
                    Circle()
                        .strokeBorder(Color.white.opacity(0.2), lineWidth: 1.0)
                        .allowsHitTesting(false)
                }
            }
            .scaleEffect(circleScale, anchor: .center)
            .position(GlassCircleMetrics.circleCenterInPanel)

            Color.clear
                .frame(width: GlassCircleMetrics.diameter, height: GlassCircleMetrics.diameter)
                .overlay(alignment: .topLeading) {
                    menuOverlay()
                }
                .position(GlassCircleMetrics.circleCenterInPanel)
        }
        .frame(width: GlassCircleMetrics.panelSize.width, height: GlassCircleMetrics.panelSize.height)
    }
}

struct GlassCircleRootView: View {
    let coordinator: NotchCoordinator
    let appState: AppState
    let presentation: GlassCirclePresentationModel

    var body: some View {
        GlassCircleView(
            presentation: presentation,
            coordinator: coordinator,
            appState: appState
        )
        .frame(width: GlassCircleMetrics.panelSize.width, height: GlassCircleMetrics.panelSize.height)
    }
}
