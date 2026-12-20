import AppKit
import QuartzCore

/// Concept 03: Menu Bar Micro-Glyph (`38×22 pt`).
///
/// Renders exclusively via Core Animation `CALayer` sublayers inside
/// `NSStatusBarButton` so per-frame animation never reassigns `button.image`
/// or triggers WindowServer / RunningBoard XPC updates (see `StatusItemAppearance`).
@MainActor
final class MenuBarMicroGlyphView: NSView {
    enum Phase: Equatable {
        case idle
        case listening
        case memo
        case command
        case processing
        case done
        case error

        static func from(_ state: NotchOverlayState) -> Phase {
            switch state {
            case .recording(let mode, _, _):
                switch mode {
                case .dictation: return .listening
                case .memo: return .memo
                case .command: return .command
                }
            case .command(.listening):
                return .command
            case .processing, .command(.thinking):
                return .processing
            case .done:
                return .done
            case .command(.result(_, let success)):
                return success ? .done : .error
            case .error:
                return .error
            case .idle, .notice, .hotMic:
                return .idle
            }
        }

        var needsAnimationTimer: Bool {
            switch self {
            case .listening, .memo, .command, .processing: return true
            case .idle, .done, .error: return false
            }
        }
    }

    static let viewSize = NSSize(width: 38, height: 22)

    private var apertureDots: [CALayer] = []
    private let coreDotLayer = CALayer()
    private let lockRingLayer = CAShapeLayer()
    private var tickLayers: [CALayer] = []

    private var levelProvider: (() -> Float)?
    private var hoverTrackingArea: NSTrackingArea?
    private var isPointerInside = false
    /// Pointer entered (true, with the glyph's rect on screen) or left (false).
    /// Clicks still pass through to the status item's menu.
    var onHoverChanged: ((Bool, CGRect) -> Void)?
    private var phase: Phase = .idle
    private var isLocked = false
    private var timer: Timer?
    private var startTime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var cachedReduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    private var cachedInkCGColor: CGColor = NSColor.labelColor.cgColor
    private var accessibilityObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayers()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Click-through so clicks always open the status item's NSMenu.
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateContentsScale()
        if window == nil, isPointerInside {
            isPointerInside = false
            onHoverChanged?(false, .zero)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard hoverTrackingArea == nil else { return }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isPointerInside, let window else { return }
        isPointerInside = true
        onHoverChanged?(true, window.convertToScreen(convert(bounds, to: nil)))
    }

    override func mouseExited(with event: NSEvent) {
        guard isPointerInside else { return }
        isPointerInside = false
        onHoverChanged?(false, .zero)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateContentsScale()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshCachedInkColor()
        renderFrame(at: ProcessInfo.processInfo.systemUptime)
    }

    override func removeFromSuperview() {
        stop()
        super.removeFromSuperview()
    }

    func start(
        levelProvider: @escaping @MainActor () -> Float,
        phase: Phase,
        locked: Bool
    ) {
        self.levelProvider = levelProvider
        self.phase = phase
        self.isLocked = locked
        self.startTime = ProcessInfo.processInfo.systemUptime
        refreshCachedReduceMotion()
        refreshCachedInkColor()
        installAccessibilityObserverIfNeeded()

        updateContentsScale()
        renderFrame(at: startTime)
        syncTimerForCurrentPhase()
    }

    func update(phase: Phase, locked: Bool) {
        guard self.phase != phase || self.isLocked != locked else { return }
        self.phase = phase
        self.isLocked = locked
        syncTimerForCurrentPhase()
        renderFrame(at: ProcessInfo.processInfo.systemUptime)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        levelProvider = nil
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
            self.accessibilityObserver = nil
        }
    }

    private func installAccessibilityObserverIfNeeded() {
        guard accessibilityObserver == nil else { return }
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshCachedReduceMotion()
            }
        }
    }

    private func refreshCachedReduceMotion() {
        cachedReduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func refreshCachedInkColor() {
        var resolved = NSColor.labelColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = NSColor.labelColor.cgColor
        }
        cachedInkCGColor = resolved
    }

    private func syncTimerForCurrentPhase() {
        guard phase.needsAnimationTimer else {
            timer?.invalidate()
            timer = nil
            return
        }
        guard timer == nil else { return }
        let interval = cachedReduceMotion ? 0.125 : (1.0 / 30.0)
        let newTimer = Timer(timeInterval: interval, repeats: true) { [weak self] firedTimer in
            MainActor.assumeIsolated {
                guard let self else {
                    firedTimer.invalidate()
                    return
                }
                self.renderFrame(at: ProcessInfo.processInfo.systemUptime)
            }
        }
        RunLoop.main.add(newTimer, forMode: .common)
        self.timer = newTimer
    }

    private func configureLayers() {
        let root = CALayer()
        root.bounds = CGRect(origin: .zero, size: Self.viewSize)
        root.position = CGPoint(x: Self.viewSize.width / 2, y: Self.viewSize.height / 2)
        // AppKit layer-hosting views must assign `self.layer` before enabling `wantsLayer`.
        self.layer = root
        wantsLayer = true

        let center = CGPoint(x: 9.0, y: 11.0)

        for idx in 0..<8 {
            let dot = CALayer()
            dot.bounds = CGRect(x: 0, y: 0, width: 1.6, height: 1.6)
            dot.cornerRadius = 0.8
            let angle = (Double(idx) / 8.0) * .pi * 2 - .pi / 2
            dot.position = CGPoint(
                x: center.x + CGFloat(cos(angle) * 4.5),
                y: center.y + CGFloat(sin(angle) * 4.5)
            )
            root.addSublayer(dot)
            apertureDots.append(dot)
        }

        coreDotLayer.bounds = CGRect(x: 0, y: 0, width: 4.4, height: 4.4)
        coreDotLayer.cornerRadius = 2.2
        coreDotLayer.position = center
        root.addSublayer(coreDotLayer)

        let ringRect = CGRect(x: center.x - 6.5, y: center.y - 6.5, width: 13.0, height: 13.0)
        lockRingLayer.path = CGPath(ellipseIn: ringRect, transform: nil)
        lockRingLayer.fillColor = nil
        lockRingLayer.lineWidth = 0.7
        lockRingLayer.isHidden = true
        root.addSublayer(lockRingLayer)

        for idx in 0..<4 {
            let tick = CALayer()
            tick.bounds = CGRect(x: 0, y: 0, width: 1.5, height: 1.5)
            tick.cornerRadius = 0.75
            tick.position = CGPoint(x: 20.75 + CGFloat(idx) * 4.5, y: 11.0)
            root.addSublayer(tick)
            tickLayers.append(tick)
        }

        updateContentsScale()
    }

    private func updateContentsScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        layer?.contentsScale = scale
        coreDotLayer.contentsScale = scale
        lockRingLayer.contentsScale = scale
        for dot in apertureDots { dot.contentsScale = scale }
        for tick in tickLayers { tick.contentsScale = scale }
    }

    private func renderFrame(at now: TimeInterval) {
        let elapsed = max(0, now - startTime)
        let reduceMotion = cachedReduceMotion
        let rawLevel = Double(min(max(levelProvider?() ?? 0, 0), 1))
        let level = (phase == .listening || phase == .memo || phase == .command) ? rawLevel : 0
        let inkCGColor = cachedInkCGColor

        let commandColor = NSColor(srgbRed: 0.96, green: 0.62, blue: 0.04, alpha: 1).cgColor
        let memoColor = NSColor(srgbRed: 0.98, green: 0.44, blue: 0.42, alpha: 1).cgColor
        let doneColor = NSColor(srgbRed: 0.20, green: 0.83, blue: 0.60, alpha: 1).cgColor
        let errorColor = NSColor(srgbRed: 0.96, green: 0.36, blue: 0.36, alpha: 1).cgColor

        let ringColor: CGColor
        let coreColor: CGColor
        switch phase {
        case .command:
            ringColor = commandColor
            coreColor = commandColor
        case .memo:
            ringColor = inkCGColor
            coreColor = memoColor
        case .done:
            ringColor = doneColor
            coreColor = doneColor
        case .error:
            ringColor = errorColor
            coreColor = errorColor
        case .listening, .processing, .idle:
            ringColor = inkCGColor
            coreColor = inkCGColor
        }

        let center = CGPoint(x: 9.0, y: 11.0)
        let weights: [Double] = [0.55, 1.0, 0.80, 0.45]

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let ringRadius = 4.3 + (phase == .listening || phase == .memo || phase == .command ? level * 0.7 : 0)
        for (idx, dot) in apertureDots.enumerated() {
            let angle = (Double(idx) / 8.0) * .pi * 2 - .pi / 2
            dot.position = CGPoint(
                x: center.x + CGFloat(cos(angle) * ringRadius),
                y: center.y + CGFloat(sin(angle) * ringRadius)
            )
            dot.backgroundColor = ringColor

            let alpha: Float
            switch phase {
            case .processing:
                if reduceMotion {
                    alpha = 0.45
                } else {
                    let wave = max(0, cos(angle + elapsed * 4.6))
                    alpha = Float(0.14 + 0.86 * pow(wave, 5))
                }
            case .done:
                alpha = 0.55
            case .error:
                alpha = 0.72
            case .listening, .memo, .command:
                let harmonic = reduceMotion ? 0.85 : (0.62 + 0.38 * sin(elapsed * 9.0 + Double(idx) * 2.1))
                alpha = Float(min(1, 0.2 + 0.8 * min(1, level * 1.45) * harmonic))
            case .idle:
                alpha = 0.25
            }
            dot.opacity = alpha
        }

        coreDotLayer.backgroundColor = coreColor
        let coreScale: CGFloat
        switch phase {
        case .processing:
            coreScale = reduceMotion ? 0.72 : CGFloat(0.65 + 0.12 * sin(elapsed * 3.0))
            coreDotLayer.opacity = 0.65
        case .done, .error:
            coreScale = 1.05
            coreDotLayer.opacity = 1.0
        case .listening, .memo, .command:
            coreScale = CGFloat(0.60 + 0.45 * min(1, level * 1.25))
            coreDotLayer.opacity = 1.0
        case .idle:
            coreScale = 0.55
            coreDotLayer.opacity = 0.5
        }
        coreDotLayer.transform = CATransform3DMakeScale(coreScale, coreScale, 1)

        let showLockRing = isLocked && (phase == .listening || phase == .memo || phase == .command)
        lockRingLayer.isHidden = !showLockRing
        if showLockRing {
            lockRingLayer.strokeColor = inkCGColor
            lockRingLayer.opacity = 0.55
        }

        let tickColor: CGColor = switch phase {
        case .command: commandColor
        case .done: doneColor
        case .error: errorColor
        default: inkCGColor
        }

        for (idx, tick) in tickLayers.enumerated() {
            tick.backgroundColor = tickColor
            let height: CGFloat
            let alpha: Float
            switch phase {
            case .processing:
                height = reduceMotion ? 3.5 : CGFloat(1.5 + 5.0 * max(0, sin(elapsed * 7.0 - Double(idx) * 0.9)))
                alpha = 0.85
            case .done, .error:
                height = 1.5
                alpha = 0.65
            case .listening, .memo, .command:
                let wave = reduceMotion ? 0.85 : (0.7 + 0.3 * sin(elapsed * 11.0 + Double(idx) * 2.1))
                height = CGFloat(1.5 + 11.0 * min(1, level * weights[idx] * 1.35 * wave))
                alpha = 0.92
            case .idle:
                height = 1.5
                alpha = 0.4
            }
            tick.bounds = CGRect(x: 0, y: 0, width: 1.5, height: height)
            tick.opacity = alpha
        }

        CATransaction.commit()
    }
}
