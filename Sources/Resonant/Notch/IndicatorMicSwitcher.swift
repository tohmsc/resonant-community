import AppKit
import Observation
import SwiftUI

// MARK: - Policy (pure, unit-tested)

/// One row in the indicator's mic picker.
struct MicSwitcherOption: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let isSelected: Bool
}

/// What the compact mic card next to an indicator says, and which mics its
/// picker lists. The card names the mic and nothing else. A fallback (another
/// mic standing in for the chosen one) gets one quiet cue on the row, an
/// orange mic glyph, and its reason as a tooltip above the card.
enum MicSwitcherPolicy {
    /// The mic name never stretches the card past this (pt); longer names end in "…".
    static let maxNameWidth: CGFloat = 168
    /// The picker stays short; the full list lives in Settings.
    static let maxListedDevices = 6
    /// Width of the open picker (pt).
    static let pickerWidth: CGFloat = 248

    /// The card's name: the device name without generic noise, e.g.
    /// "Yeti Stereo Microphone" → "Yeti Stereo".
    static func displayName(for info: RecordingMicrophoneInfo) -> String {
        let compact = MicLabelFormatter.compactName(info.name, maxCharacters: 40)
        return compact.isEmpty ? info.name : compact
    }

    /// The fallback warning, shown as a small tooltip above the card (never
    /// inline on the card row), only for a fallback: "Yeti Stereo unavailable".
    /// "Selected in Settings", "System default" and "Automatic priority" are
    /// not worth showing.
    static func fallbackTooltip(for info: RecordingMicrophoneInfo) -> String? {
        guard info.isFallback else { return nil }
        if let unavailable = info.unavailableName {
            let compact = MicLabelFormatter.compactName(unavailable, maxCharacters: 24)
            return "\(compact.isEmpty ? unavailable : compact) unavailable"
        }
        return "Fallback"
    }

    /// What VoiceOver reads for the card: the mic, plus the warning the
    /// tooltip shows visually.
    static func accessibilityLabel(for info: RecordingMicrophoneInfo) -> String {
        let base = "Microphone: \(info.name)"
        guard let warning = fallbackTooltip(for: info) else { return base }
        return "\(base). \(warning)"
    }

    /// Mic glyph tint: the one quiet fallback cue on the chip and the card.
    static func glyphIsWarning(_ info: RecordingMicrophoneInfo) -> Bool { info.isFallback }

    /// "Next recording" note after a pick: the picked name, or nil when the
    /// pick is the mic already recording. Two mics can share a name, so then
    /// the checked row (before the pick) decides instead.
    static func pendingName(
        picking option: MicSwitcherOption,
        options: [MicSwitcherOption],
        recordingName: String?
    ) -> String? {
        let previouslyCheckedID = options.first(where: \.isSelected)?.id
        let sharesRecordingName = options.filter { $0.name == recordingName }.count > 1
        let isAlreadyRecording = sharesRecordingName
            ? option.id == previouslyCheckedID
            : option.name == recordingName
        return isAlreadyRecording ? nil : option.name
    }

    /// Inputs the router could use now (`MicrophoneRoutingPolicy.isSelectable`),
    /// the chosen one checked. With an explicit device
    /// selection that device is checked; otherwise the one now recording.
    /// The checked mic is always listed, even past `limit`.
    static func options(
        devices: [AudioInputDevice],
        selection: MicrophoneSelection,
        capturingUID: String?,
        lidClosed: Bool,
        limit: Int = maxListedDevices
    ) -> [MicSwitcherOption] {
        let selectedUID: String? = {
            if case .device(let uid) = selection { return uid }
            return capturingUID
        }()
        var seen = Set<String>()
        let available = devices.filter { device in
            guard MicrophoneRoutingPolicy.isSelectable(device, lidClosed: lidClosed),
                  !device.name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
            return seen.insert(device.id).inserted
        }
        var listed = Array(available.prefix(max(1, limit)))
        if let selectedUID,
           !listed.contains(where: { $0.id == selectedUID }),
           let selected = available.first(where: { $0.id == selectedUID }) {
            listed[listed.count - 1] = selected
        }
        return listed.map { device in
            MicSwitcherOption(id: device.id, name: device.name, isSelected: device.id == selectedUID)
        }
    }
}

// MARK: - Card model & view

@MainActor
@Observable
final class MicSwitcherCardModel {
    var info: RecordingMicrophoneInfo?
    var options: [MicSwitcherOption] = []
    var isExpanded = false
    /// Picked during this recording; it takes over from the next one.
    var pendingName: String?
}

struct MicSwitcherCardView: View {
    let model: MicSwitcherCardModel
    var shadowBleed: CGFloat = 10
    var onToggle: () -> Void = {}
    var onSelect: (MicSwitcherOption) -> Void = { _ in }
    var onHoverChange: (Bool) -> Void = { _ in }

    var body: some View {
        VStack(spacing: 4) {
            if let tooltip = model.info.flatMap(MicSwitcherPolicy.fallbackTooltip(for:)) {
                MicSwitcherTooltip(text: tooltip)
                    .accessibilityHidden(true) // read as part of the card's label
                    // At the notch it sits where the header was; clicking it
                    // opens the picker like the name does.
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onToggle)
            }
            card
        }
        .overlay {
            // The tooltip counts as part of the card, so the pointer can rest
            // on it without the card closing.
            AlwaysActiveHoverOverlay { hovering, _ in onHoverChange(hovering) }
        }
        .environment(\.colorScheme, .dark)
        .padding(shadowBleed)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let info = model.info {
                header(info)
                if model.isExpanded {
                    picker
                }
            }
        }
        .frame(width: model.isExpanded ? MicSwitcherPolicy.pickerWidth : nil, alignment: .leading)
        .fixedSize(horizontal: !model.isExpanded, vertical: true)
        .background(IndicatorCardBackground())
    }

    private func header(_ info: RecordingMicrophoneInfo) -> some View {
        HStack(spacing: 6) {
            // Glyph and name open the picker too, not just the chevron.
            HStack(spacing: 7) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(
                        MicSwitcherPolicy.glyphIsWarning(info)
                            ? AnyShapeStyle(Color.orange)
                            : AnyShapeStyle(Color.white.opacity(0.62))
                    )
                VStack(alignment: .leading, spacing: 1) {
                    Text(MicSwitcherPolicy.displayName(for: info))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: MicSwitcherPolicy.maxNameWidth, alignment: .leading)
                        .fixedSize(horizontal: !model.isExpanded, vertical: false)
                    if let pending = model.pendingName {
                        Text("Next recording: \(pending)")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: MicSwitcherPolicy.maxNameWidth, alignment: .leading)
                    }
                }
                if model.isExpanded {
                    Spacer(minLength: 6)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onToggle)

            MicSwitcherToggleButton(isExpanded: model.isExpanded, action: onToggle)
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(MicSwitcherPolicy.accessibilityLabel(for: info))
    }

    private var picker: some View {
        VStack(alignment: .leading, spacing: 1) {
            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 0.5)
                .padding(.bottom, 4)
            ForEach(model.options) { option in
                MicSwitcherRow(option: option) { onSelect(option) }
            }
            if model.options.isEmpty {
                Text("No microphones found")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
            }
            Text("Takes effect on your next recording.")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.5))
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 7)
        }
        .padding(.horizontal, 4)
    }
}

/// The chevron that opens and closes the picker: 22pt hit target, a faint
/// circle that brightens on hover.
private struct MicSwitcherToggleButton: View {
    let isExpanded: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white.opacity(isHovered ? 0.95 : 0.72))
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.white.opacity(isHovered ? 0.16 : 0.07)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in isHovered = hovering }
        }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .accessibilityLabel(isExpanded ? "Close microphone list" : "Change microphone")
    }
}

/// The fallback warning above the card: a small dark label, shown at once
/// with the card (no delay, no fade).
private struct MicSwitcherTooltip: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.white.opacity(0.86))
            .lineLimit(1)
            .fixedSize() // hugs its text; `fallbackTooltip` caps the name at 24 characters
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(IndicatorCardBackground(cornerRadius: 6))
    }
}

private struct MicSwitcherRow: View {
    let option: MicSwitcherOption
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: "checkmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.92))
                    .opacity(option.isSelected ? 1 : 0)
                    .frame(width: 11)
                Text(option.name)
                    .font(.system(size: 11.5, weight: option.isSelected ? .semibold : .medium))
                    .foregroundStyle(.white.opacity(option.isSelected ? 0.95 : 0.8))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 7)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(isHovered ? 0.12 : 0))
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in isHovered = hovering }
        }
        .accessibilityLabel(option.name)
        .accessibilityAddTraits(option.isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

/// The dark card every indicator companion uses (mic card, live words,
/// errors). Plain SwiftUI so it also renders offscreen.
struct IndicatorCardBackground: View {
    var cornerRadius: CGFloat = 10

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        shape
            .fill(Color(red: 0.105, green: 0.105, blue: 0.115).opacity(0.96))
            .overlay(shape.strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5))
            .compositingGroup()
            .shadow(color: .black.opacity(0.30), radius: 8, y: 3)
    }
}

// MARK: - Popover controller

/// The compact mic card beside an indicator (pill or notch mic chip, Glass
/// Orb, small micro indicators). It shows at once on hover, stays while the
/// pointer is on the indicator or the card, and its chevron (or the mic name) opens
/// a short picker in place. Picking a mic goes through the same selection
/// path as Settings and the menu bar.
@MainActor
@Observable
final class MicSwitcherPopoverController {
    static let shared = MicSwitcherPopoverController()

    /// Observed by the indicator companions so they don't stack on the card.
    private(set) var isPresented = false

    @ObservationIgnored var optionsProvider: (@MainActor () -> [MicSwitcherOption])?
    /// Saves the pick. Returns false when the mic is no longer usable (it was
    /// unplugged or the lid closed after the list opened); nothing is saved
    /// and the list refreshes instead.
    @ObservationIgnored var onSelect: (@MainActor (String) -> Bool)?
    /// Where the chosen indicator is, for opening the picker without a
    /// hover (VoiceOver), when the chip has no remembered screen rect.
    @ObservationIgnored var fallbackAnchorProvider: (@MainActor () -> (rect: CGRect, edge: FloatingTooltipEdge)?)?

    @ObservationIgnored private let model = MicSwitcherCardModel()
    @ObservationIgnored private var panel: NonActivatingPillPanel?
    @ObservationIgnored private var hostingView: FirstMouseHostingView<MicSwitcherCardView>?
    @ObservationIgnored private var owner: UUID?
    @ObservationIgnored private var anchorScreenRect: CGRect = .zero
    @ObservationIgnored private var edge: FloatingTooltipEdge = .above
    @ObservationIgnored private var isAnchorHovered = false
    @ObservationIgnored private var isCardHovered = false
    @ObservationIgnored private var hideTask: Task<Void, Never>?
    @ObservationIgnored private var outsideClickMonitor: Any?
    @ObservationIgnored private var localClickMonitor: Any?

    static let shadowBleed: CGFloat = 10
    /// Time to travel from the indicator onto the card before it closes. The
    /// card opens with no delay; this is only the exit grace.
    static let exitGrace: Duration = .milliseconds(280)

    private init() {}

    /// The pointer is on an indicator's mic affordance. Shows at once.
    func beginHover(
        _ info: RecordingMicrophoneInfo?,
        anchorScreenRect: CGRect,
        edge: FloatingTooltipEdge,
        owner: UUID
    ) {
        guard let info, !anchorScreenRect.isEmpty else { return }
        hideTask?.cancel()
        hideTask = nil
        if self.owner != owner {
            self.owner = owner
            model.isExpanded = false
            model.pendingName = nil
        }
        isAnchorHovered = true
        // Indicators re-sync on every level tick; only re-place on a change.
        let unchanged = isPresented
            && self.anchorScreenRect == anchorScreenRect
            && self.edge == edge
            && model.info == info
        guard !unchanged else { return }
        self.anchorScreenRect = anchorScreenRect
        self.edge = edge
        model.info = info
        present()
    }

    /// Opens the picker directly, without a pointer (VoiceOver's "Change
    /// microphone" action on a mic chip). Uses the chip's last known screen
    /// rect, or the chosen indicator's position.
    func openPicker(
        _ info: RecordingMicrophoneInfo?,
        anchorScreenRect: CGRect,
        edge: FloatingTooltipEdge,
        owner: UUID
    ) {
        guard let info else { return }
        var anchor = (rect: anchorScreenRect, edge: edge)
        if anchor.rect.isEmpty {
            guard let fallback = fallbackAnchorProvider?(), !fallback.rect.isEmpty else { return }
            anchor = fallback
        }
        hideTask?.cancel()
        hideTask = nil
        if self.owner != owner {
            self.owner = owner
            model.pendingName = nil
        }
        // Not a hover: the card closes normally once the picker is done.
        isAnchorHovered = false
        self.anchorScreenRect = anchor.rect
        self.edge = anchor.edge
        model.info = info
        model.isExpanded = false
        present()
        toggleExpanded()
    }

    /// The input list changed (a mic plugged in or unplugged). An open picker
    /// shows the current inputs instead of stale rows.
    func refreshOptionsIfExpanded() {
        guard isExpanded, let fresh = optionsProvider?(), fresh != model.options else { return }
        model.options = fresh
        layout()
    }

    func endHover(owner: UUID) {
        guard self.owner == owner, isAnchorHovered else { return }
        isAnchorHovered = false
        scheduleHideIfIdle()
    }

    /// The mic changed while the card is up.
    func update(_ info: RecordingMicrophoneInfo?, owner: UUID) {
        guard self.owner == owner, isPresented else { return }
        guard let info else { dismiss(); return }
        if model.info != info {
            model.info = info
            layout()
        }
    }

    /// The picker is open. Escape closes it (and does nothing else).
    var isExpanded: Bool { isPresented && model.isExpanded }

    /// Escape, offered by the hotkey path before it cancels a recording.
    /// Closes an open picker and returns true; otherwise returns false and
    /// Escape keeps its usual meaning.
    func consumeEscape() -> Bool {
        guard isExpanded else { return false }
        dismiss()
        return true
    }

    /// The owning chip left the screen (style change, indicator torn down).
    /// Unlike `endHover`, this also closes an open picker.
    func ownerDisappeared(_ owner: UUID) {
        dismiss(owner: owner)
    }

    /// Recording ended, the indicator moved away or is being dragged.
    func dismiss(owner: UUID? = nil) {
        if let owner, self.owner != owner { return }
        hideTask?.cancel()
        hideTask = nil
        isAnchorHovered = false
        isCardHovered = false
        self.owner = nil
        model.isExpanded = false
        model.pendingName = nil
        removeMonitors()
        guard isPresented else { return }
        isPresented = false
        panel?.orderOut(nil)
    }

    // MARK: Private

    private func present() {
        let panel = ensurePanel()
        layout()
        if !isPresented {
            isPresented = true
            panel.alphaValue = 1
            IndicatorOverlayWindowSupport.presentFloatingPanel(
                panel,
                level: IndicatorOverlayWindowSupport.calloutWindowLevel
            )
        }
    }

    private func toggleExpanded() {
        model.isExpanded.toggle()
        if model.isExpanded {
            model.options = optionsProvider?() ?? []
            installMonitors()
        } else {
            removeMonitors()
            scheduleHideIfIdle()
        }
        layout()
    }

    private func select(_ option: MicSwitcherOption) {
        guard onSelect?(option.id) == true else {
            model.options = optionsProvider?() ?? []
            layout()
            return
        }
        model.pendingName = MicSwitcherPolicy.pendingName(
            picking: option,
            options: model.options,
            recordingName: model.info?.name
        )
        model.options = optionsProvider?() ?? model.options
        model.isExpanded = false
        removeMonitors()
        layout()
        scheduleHideIfIdle()
    }

    private func handleCardHover(_ hovering: Bool) {
        isCardHovered = hovering
        if hovering {
            hideTask?.cancel()
            hideTask = nil
        } else {
            scheduleHideIfIdle()
        }
    }

    private func scheduleHideIfIdle() {
        guard isPresented, !model.isExpanded else { return }
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.exitGrace)
            guard let self, !Task.isCancelled else { return }
            self.hideTask = nil
            guard !self.isAnchorHovered, !self.isCardHovered, !self.model.isExpanded else { return }
            self.dismiss()
        }
    }

    private func ensurePanel() -> NonActivatingPillPanel {
        if let panel { return panel }
        let view = makeView()
        let host = FirstMouseHostingView(rootView: view)
        host.sizingOptions = []
        let panel = NonActivatingPillPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        IndicatorOverlayWindowSupport.configureFloatingPanel(
            panel,
            level: IndicatorOverlayWindowSupport.calloutWindowLevel
        )
        panel.ignoresMouseEvents = false
        panel.sharingType = .none
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.tabbingMode = .disallowed
        panel.contentView = host
        self.panel = panel
        self.hostingView = host
        return panel
    }

    private func makeView() -> MicSwitcherCardView {
        MicSwitcherCardView(
            model: model,
            shadowBleed: Self.shadowBleed,
            onToggle: { [weak self] in self?.toggleExpanded() },
            onSelect: { [weak self] option in self?.select(option) },
            onHoverChange: { [weak self] hovering in self?.handleCardHover(hovering) }
        )
    }

    private func layout() {
        guard let panel, let hostingView else { return }
        let fitted = hostingView.fittingSize
        let panelSize = CGSize(width: ceil(fitted.width), height: ceil(fitted.height))
        let cardSize = CGSize(
            width: max(0, panelSize.width - Self.shadowBleed * 2),
            height: max(0, panelSize.height - Self.shadowBleed * 2)
        )
        let center = CGPoint(x: anchorScreenRect.midX, y: anchorScreenRect.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main
        let clampRect = (screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)).insetBy(dx: 8, dy: 8)
        let cardOrigin = FloatingTooltipPlacement.cardOrigin(
            cardSize: cardSize,
            anchor: anchorScreenRect,
            edge: edge,
            clampRect: clampRect
        )
        let frame = CGRect(
            x: cardOrigin.x - Self.shadowBleed,
            y: cardOrigin.y - Self.shadowBleed,
            width: panelSize.width,
            height: panelSize.height
        )
        hostingView.frame = NSRect(origin: .zero, size: panelSize)
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
        }
    }

    private func installMonitors() {
        if outsideClickMonitor == nil {
            // Clicks in other apps close the open picker.
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.dismiss() }
            }
        }
        if localClickMonitor == nil {
            // Clicks in Resonant's own windows (Settings, the indicator)
            // close it too; clicks inside the picker pass through untouched.
            // The event is never swallowed and the panel never becomes key.
            localClickMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if Self.isOutsidePicker(eventWindow: event.window, picker: self.panel) {
                        self.dismiss()
                    }
                }
                return event
            }
        }
        // Escape is not monitored here: the hotkey path offers it to
        // `consumeEscape()` first, so it can't also cancel the recording.
    }

    /// A local click belongs to the picker only when it lands in its panel.
    nonisolated static func isOutsidePicker(eventWindow: NSWindow?, picker: NSWindow?) -> Bool {
        guard let picker else { return true }
        return eventWindow !== picker
    }

    private func removeMonitors() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
            self.localClickMonitor = nil
        }
    }
}
