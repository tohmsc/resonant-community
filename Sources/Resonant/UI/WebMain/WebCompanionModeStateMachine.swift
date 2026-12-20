import CoreGraphics
import Foundation

/// The floating companion's presentation as a pure value: which layout it
/// shows, whether it is on screen, how a mode request from the page changes
/// that, and the panel geometry for each layout. `WebMeetingCompanionController`
/// owns one and applies its results to the real `NSPanel`.
struct WebCompanionModeStateMachine: Sendable, Equatable {

    enum Mode: String, Sendable, Equatable, CaseIterable {
        case dock                    // compact floating pill
        case dockOpen = "dock-open"  // legacy alias normalized to .dock
        case detect                  // compact "Meeting detected" card
        case panel                   // compact control popover anchored at pill Y

        /// The edge pill, narrow or legacy alias.
        var isTab: Bool { self == .dock || self == .dockOpen }
    }

    enum Phase: Equatable, Sendable {
        case idle, visible, hidden
    }

    /// What a mode request from the page means for the panel.
    struct Transition: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            /// The page picked a layout; size the panel for `mode`.
            case changeMode
            /// "close" while a meeting is being captured: dock to the edge tab
            /// instead of hiding, so the recording stays visible and stoppable.
            case closeToDock
            /// "close" with nothing being captured: hide the companion.
            case closeAndHide
            /// A stale mode request (such as "detect" while recording) was
            /// rejected; replay the authoritative native mode without mutating state.
            case replayCurrentMode
        }

        let kind: Kind
        let previousMode: Mode
        let mode: Mode
        /// The tab's widen/narrow is animated by the page (CSS), so the window
        /// jumps to size; panel and card changes animate.
        let shouldAnimate: Bool
        /// Opening the notes panel is the user choosing it expanded (`true`);
        /// leaving the panel for the card or tab is choosing it collapsed
        /// (`false`); tab resizes and closes say nothing (`nil`).
        let userExpandedChoiceDelta: Bool?

        var isClose: Bool { kind == .closeToDock || kind == .closeAndHide }
    }

    enum Layout {
        static let dock = CGSize(width: 264, height: 44)
        static let dockOpen = CGSize(width: 264, height: 44)
        static let detect = CGSize(width: 200, height: 244)
        static let panel = CGSize(width: 280, height: 220)
        static let panelInset: CGFloat = 12
    }

    /// Where the tab sits until you drag it: 62% of the way up the screen.
    static let defaultDockFraction: Double = 0.62

    private(set) var phase: Phase = .idle
    private(set) var mode: Mode = .dock

    init() {}

    // MARK: Transitions

    mutating func applyShow(mode: Mode) {
        phase = .visible
        self.mode = mode
    }

    /// A layout chosen by the app (not the page), shown or not.
    mutating func applySetMode(_ mode: Mode) {
        self.mode = mode
    }

    mutating func applyHide() {
        guard phase != .idle else { return }
        phase = .hidden
    }

    /// A `companion.mode` request from the page: one of the `Mode` raw values
    /// or "close". Anything else falls back to the docked tab.
    mutating func applyClientMode(_ raw: String, activeRecording: Bool) -> Transition {
        let previous = mode
        if raw == "close" {
            guard activeRecording else {
                phase = .hidden
                return Transition(kind: .closeAndHide, previousMode: previous, mode: previous, shouldAnimate: false, userExpandedChoiceDelta: nil)
            }
            mode = .dock
            // The host's close handler records the collapse itself.
            return Transition(kind: .closeToDock, previousMode: previous, mode: .dock, shouldAnimate: !previous.isTab, userExpandedChoiceDelta: nil)
        }
        let next: Mode = (raw == "dock-open") ? .dock : (Mode(rawValue: raw) ?? .dock)
        if activeRecording && next == .detect {
            return Transition(
                kind: .replayCurrentMode,
                previousMode: previous,
                mode: previous,
                shouldAnimate: false,
                userExpandedChoiceDelta: nil
            )
        }
        let tabResize = previous.isTab && next.isTab
        let delta: Bool?
        if tabResize {
            delta = nil
        } else if next == .panel {
            delta = true
        } else if previous == .panel {
            delta = false
        } else {
            delta = nil
        }
        mode = next
        return Transition(kind: .changeMode, previousMode: previous, mode: next, shouldAnimate: !tabResize, userExpandedChoiceDelta: delta)
    }

    // MARK: Geometry

    /// The panel's frame in screen coordinates. The tab sits on the right edge
    /// at `dockFraction` of the screen height. `.detect` anchors flush right at
    /// the tab's baseline so it holds the tab and the tooltip above it, clamped
    /// down inside `visibleFrame` when the tab is near the top edge.
    static func frame(for mode: Mode, visibleFrame visible: CGRect, dockFraction: Double) -> CGRect {
        let minY = min(visible.minY + Layout.panelInset, visible.maxY)
        switch mode {
        case .dock, .dockOpen:
            let size = Layout.dock
            let y = dockY(in: visible, height: size.height, dockFraction: dockFraction)
            let maxY = max(minY, visible.maxY - size.height - Layout.panelInset)
            return CGRect(
                x: visible.maxX - size.width - Layout.panelInset,
                y: min(max(y, minY), maxY),
                width: size.width,
                height: size.height
            )
        case .detect:
            let size = Layout.detect
            let y = dockY(in: visible, height: size.height, dockFraction: dockFraction)
            let maxY = max(minY, visible.maxY - size.height - Layout.panelInset)
            return CGRect(
                x: visible.maxX - size.width - Layout.panelInset,
                y: min(max(y, minY), maxY),
                width: size.width,
                height: size.height
            )
        case .panel:
            let size = Layout.panel
            let y = dockY(in: visible, height: Layout.dock.height, dockFraction: dockFraction)
            let maxY = max(minY, visible.maxY - size.height - Layout.panelInset)
            return CGRect(
                x: visible.maxX - size.width - Layout.panelInset,
                y: min(max(y, minY), maxY),
                width: size.width,
                height: size.height
            )
        }
    }

    /// The tab's bottom edge for a saved height fraction, kept on screen.
    static func dockY(in visible: CGRect, height: CGFloat, dockFraction: Double) -> CGFloat {
        let y = visible.minY + CGFloat(sanitizedDockFraction(dockFraction)) * visible.height
        return min(max(y, visible.minY), visible.maxY - height)
    }

    /// The height fraction to remember after the tab was dropped with its
    /// bottom edge at `minY`: clamped on screen, relative to `visibleFrame`.
    static func clampedDockFraction(minY: CGFloat, height: CGFloat, visibleFrame visible: CGRect) -> Double {
        let y = min(max(minY, visible.minY), visible.maxY - height)
        let fraction = Double(y - visible.minY) / Double(max(visible.height, 1))
        return fraction.isFinite ? fraction : defaultDockFraction
    }

    /// A stored fraction outside 0…1 lands on the same clamped edge as 0 or 1;
    /// a non-number (corrupt defaults) falls back to the default height.
    static func sanitizedDockFraction(_ fraction: Double) -> Double {
        guard fraction.isFinite else { return defaultDockFraction }
        return min(max(fraction, 0), 1)
    }
}
