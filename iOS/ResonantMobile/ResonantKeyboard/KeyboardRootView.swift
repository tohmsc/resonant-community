import SwiftUI
import UIKit

/// Resonant Voice keyboard: a hardware-calm, voice-first layout on the shared `ResonantDesign` tokens.
///
///   ┌──────────────────────────────────────────────┐
///   │ ● Ready · On-Device Speech          OFFLINE  │  status + live partial transcript
///   │ ┌──────────────────────────────────────────┐ │
///   │ │  (mic)   Tap to dictate     ▁▃▅▇▅▃▁      │ │  voice trigger (tap OR hold)
///   │ └──────────────────────────────────────────┘ │
///   │ [ . ][ , ][ ? ][ ! ]             [ ↶ Undo ]  │  punctuation + verified undo
///   │ [🌐][          space          ][ ⌫ ][return] │  utility bar
///   └──────────────────────────────────────────────┘
///
/// Behaviour: mutually exclusive touch state machines for tap vs hold on the Dictate trigger and
/// for single-delete vs hold-to-repeat on Backspace (zero double-triggers). A cold session never
/// opens URLs from the extension; it shows guidance to arm voice typing in the Resonant app.
/// Zero network calls, zero sparkle/star icons, and the only per-frame work (level bars) runs
/// only while listening.
struct KeyboardRootView: View {
    let model: KeyboardSessionModel

    @Environment(\.verticalSizeClass) private var verticalSizeClass

    // Mutually-exclusive Dictate press state machine
    @State private var micTouchActive = false
    @State private var micHoldRecognized = false
    @State private var micHoldTimer: Timer?

    // Mutually-exclusive Backspace press state machine
    @State private var backspaceTouchActive = false
    @State private var backspaceHoldTimer: Timer?
    @State private var backspaceRepeatTimer: Timer?
    @State private var backspaceRepeatCount = 0

    private let punctuationKeys = [".", ",", "?", "!"]

    private var isCompact: Bool { verticalSizeClass == .compact }
    private var isTranscribing: Bool { model.isWarmAlive && model.sharedState.isTranscribing }

    var body: some View {
        VStack(spacing: isCompact ? 6 : RSpace.s2) {
            statusHeader
            primaryDictationControl
            punctuationAndUndoRow
            utilityBar
        }
        .padding(.horizontal, isCompact ? RSpace.s2 : 6)
        .padding(.top, isCompact ? 6 : RSpace.s2)
        .padding(.bottom, isCompact ? RSpace.s1 : 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(KBColor.background)
        // A finished transcript landed in this document: soft acknowledgement.
        .onChange(of: model.lastInsertedText) { _, inserted in
            if !inserted.isEmpty { RHaptics.soft() }
        }
        .onChange(of: model.isWarmAlive) { wasWarm, isWarm in
            if !wasWarm && isWarm { RHaptics.success() }
        }
        .onDisappear {
            cancelMicGestureTimers()
            stopBackspaceTimers()
        }
    }

    // MARK: - Status header

    private var statusHeader: some View {
        HStack(alignment: .center, spacing: RSpace.s2) {
            StatusDot(tone: statusTone)

            VStack(alignment: .leading, spacing: 1) {
                Text(statusHeadline)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(RColor.ink)
                    .lineLimit(1)

                if let secondary = statusSecondaryText, !isCompact || isActivelyListening || hasError {
                    Text(secondary)
                        .font(.system(size: isActivelyListening ? 13 : 11.5, weight: isActivelyListening ? .medium : .regular))
                        .foregroundStyle(hasError ? RColor.liveText : (isActivelyListening ? RColor.ink : RColor.ink3))
                        .lineLimit(1)
                        .truncationMode(.head)
                        // Live partials replace in place: no implicit animation, no width jumps.
                        .transaction { $0.animation = nil }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            trailingStatusAccessory
        }
        .frame(height: isCompact ? 28 : 36)
        .padding(.horizontal, RSpace.s1)
    }

    @ViewBuilder
    private var trailingStatusAccessory: some View {
        if isActivelyListening {
            Button {
                RHaptics.stop()
                cancelMicGestureTimers()
                model.cancelDictation()
            } label: {
                Text("Cancel")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(RColor.ink2)
                    .padding(.horizontal, RSpace.s3)
                    .frame(height: 28)
                    .background(KBColor.functionKey, in: Capsule())
                    .frame(minWidth: RSize.touch, minHeight: RSize.touch)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel dictation")
        } else if model.isWarmAlive && model.hasFullAccess {
            Text(warmBadgeText)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .tracking(0.5)
                .foregroundStyle(RColor.ink3)
                .lineLimit(1)
        }
    }

    private var warmBadgeText: String {
        if isActivelyListening {
            return "LIVE · OFFLINE"
        }
        return "OFFLINE"
    }

    // MARK: - Primary Dictation trigger (mutually exclusive tap OR hold)

    private var primaryDictationControl: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return HStack(spacing: RSpace.s3) {
            triggerGlyph

            VStack(alignment: .leading, spacing: 2) {
                Text(primaryButtonTitle)
                    .font(.system(size: 16, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(triggerForeground)
                    .lineLimit(1)
                if !isCompact {
                    Text(primaryButtonSubtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(triggerForeground.opacity(0.7))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            RLiveLevelBars(
                level: model.sharedState.audioLevel,
                isActive: isActivelyListening,
                barCount: 11,
                color: triggerForeground,
                barWidth: 3,
                spacing: 3,
                minHeight: 3
            )
            .frame(width: 72, height: 32)
            .opacity(isArmed || isActivelyListening ? 1 : 0)
        }
        .padding(.horizontal, RSpace.s3)
        .frame(maxWidth: .infinity, minHeight: isCompact ? 52 : 64, maxHeight: .infinity)
        .background(triggerBackground, in: shape)
        .overlay(shape.strokeBorder(triggerBorder, lineWidth: 1))
        .shadow(color: KBColor.keyShadow, radius: 0, x: 0, y: micTouchActive ? 0 : 1)
        .scaleEffect(micTouchActive ? 0.985 : 1)
        .offset(y: micTouchActive ? 1 : 0)
        .animation(.spring(response: 0.2, dampingFraction: 0.8), value: micTouchActive)
        .animation(.easeOut(duration: 0.18), value: isActivelyListening)
        .animation(.easeOut(duration: 0.18), value: isTranscribing)
        .contentShape(shape)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !micTouchActive else { return }
                    micTouchActive = true
                    micHoldRecognized = false
                    RHaptics.prepare()
                    micHoldTimer?.invalidate()
                    micHoldTimer = Timer.scheduledTimer(withTimeInterval: 0.28, repeats: false) { _ in
                        Task { @MainActor in
                            guard micTouchActive else { return }
                            micHoldRecognized = true
                            holdBeganHaptic()
                            model.handleHoldBegan()
                        }
                    }
                }
                .onEnded { _ in
                    let wasHold = micHoldRecognized
                    let wasListening = isActivelyListening
                    cancelMicGestureTimers()
                    if wasHold {
                        if wasListening { RHaptics.stop() }
                        model.handleHoldEnded()
                    } else {
                        tapHaptic()
                        model.handlePrimaryMicTap()
                    }
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(primaryButtonTitle)
        .accessibilityHint(primaryButtonSubtitle)
        .accessibilityAction {
            tapHaptic()
            model.handlePrimaryMicTap()
        }
    }

    @ViewBuilder
    private var triggerGlyph: some View {
        ZStack {
            Circle()
                .fill(triggerForeground.opacity(isArmed || isActivelyListening ? 0.14 : 0.06))
                .frame(width: isCompact ? 36 : 42, height: isCompact ? 36 : 42)
            if isTranscribing {
                ProgressView()
                    .controlSize(.small)
                    .tint(triggerForeground)
            } else if isActivelyListening {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(triggerForeground)
                    .frame(width: 13, height: 13)
            } else if hasReadyTranscript {
                Image(systemName: "doc.on.clipboard.fill")
                    .font(.system(size: isCompact ? 15 : 17, weight: .semibold))
                    .foregroundStyle(triggerForeground)
            } else {
                Image(systemName: isArmed ? "mic.fill" : "mic.slash")
                    .font(.system(size: isCompact ? 15 : 17, weight: .semibold))
                    .foregroundStyle(triggerForeground)
            }
        }
    }

    /// Haptic for a tap, decided from the state the tap acts on.
    private func tapHaptic() {
        if hasReadyTranscript {
            RHaptics.tap()
        } else if !isArmed {
            // Cold or no Full Access: the model shows guidance instead of acting.
            RHaptics.warning()
        } else if isActivelyListening {
            RHaptics.stop()
        } else if !isTranscribing {
            RHaptics.start()
        }
    }

    private func holdBeganHaptic() {
        if isArmed && !isActivelyListening && !isTranscribing {
            RHaptics.start()
        } else if !isArmed {
            RHaptics.warning()
        }
    }

    // MARK: - Quick punctuation + verified undo

    private var punctuationAndUndoRow: some View {
        HStack(spacing: 6) {
            ForEach(punctuationKeys, id: \.self) { symbol in
                Button {
                    RHaptics.tap()
                    model.insertLiteral(symbol)
                } label: {
                    Text(symbol)
                        .font(.system(size: 20, weight: .regular))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(KeyCapStyle(kind: .character, height: rowHeight))
                .accessibilityLabel(punctuationName(symbol))
            }

            if model.canUndoLastDictation {
                Button {
                    RHaptics.soft()
                    model.undoLastDictation()
                } label: {
                    HStack(spacing: RSpace.s1) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Undo")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .padding(.horizontal, RSpace.s2)
                    .fixedSize()
                }
                .buttonStyle(KeyCapStyle(kind: .accent, height: rowHeight))
                .transition(.scale(scale: 0.85, anchor: .trailing).combined(with: .opacity))
                .accessibilityLabel("Undo last dictation")
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: model.canUndoLastDictation)
    }

    private func punctuationName(_ symbol: String) -> String {
        switch symbol {
        case ".": return "Period"
        case ",": return "Comma"
        case "?": return "Question mark"
        case "!": return "Exclamation mark"
        default: return symbol
        }
    }

    // MARK: - Utility bar (Globe, Space, Backspace, Return)

    private var utilityBar: some View {
        HStack(spacing: 6) {
            if model.needsInputModeSwitchKey {
                Button {
                    RHaptics.tap()
                    model.advanceToNextKeyboard()
                } label: {
                    Image(systemName: "globe")
                        .font(.system(size: 18, weight: .regular))
                        .frame(width: 44)
                }
                .buttonStyle(KeyCapStyle(kind: .function, height: keyHeight))
                .accessibilityLabel("Next keyboard")
            }

            Button {
                RHaptics.tap()
                model.insertLiteral(" ")
            } label: {
                Text("space")
                    .font(.system(size: 15))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(KeyCapStyle(kind: .character, height: keyHeight))
            .accessibilityLabel("Space")

            backspaceKey

            Button {
                RHaptics.tap()
                model.insertLiteral("\n")
            } label: {
                Text("return")
                    .font(.system(size: 15))
                    .frame(width: 76)
            }
            .buttonStyle(KeyCapStyle(kind: .function, height: keyHeight))
            .accessibilityLabel("Return")
        }
    }

    /// Backspace: single immediate delete on touch-down; starts repeat only after the hold threshold.
    private var backspaceKey: some View {
        let shape = RoundedRectangle(cornerRadius: RRadius.key, style: .continuous)
        return Image(systemName: backspaceTouchActive ? "delete.left.fill" : "delete.left")
            .font(.system(size: 18, weight: .regular))
            .foregroundStyle(RColor.ink)
            .frame(width: 52, height: keyHeight)
            .background(backspaceTouchActive ? KBColor.characterKey : KBColor.functionKey, in: shape)
            .shadow(color: KBColor.keyShadow, radius: 0, x: 0, y: backspaceTouchActive ? 0 : 1)
            .offset(y: backspaceTouchActive ? 1 : 0)
            .contentShape(shape)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !backspaceTouchActive else { return }
                        backspaceTouchActive = true
                        backspaceRepeatCount = 0
                        RHaptics.tap()
                        model.deleteBackward()
                        backspaceHoldTimer?.invalidate()
                        backspaceHoldTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { _ in
                            Task { @MainActor in
                                guard backspaceTouchActive else { return }
                                backspaceRepeatTimer?.invalidate()
                                backspaceRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.085, repeats: true) { _ in
                                    Task { @MainActor in
                                        guard backspaceTouchActive else { return }
                                        model.deleteBackward()
                                        backspaceRepeatCount += 1
                                        // Light tick every few repeats so a long hold feels mechanical, not buzzy.
                                        if backspaceRepeatCount % 4 == 0 { RHaptics.tap() }
                                    }
                                }
                            }
                        }
                    }
                    .onEnded { _ in
                        stopBackspaceTimers()
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Backspace")
            .accessibilityAction {
                RHaptics.tap()
                model.deleteBackward()
            }
    }

    private var keyHeight: CGFloat { isCompact ? 36 : 44 }
    private var rowHeight: CGFloat { isCompact ? 34 : 40 }

    // MARK: - State → appearance

    private var isActivelyListening: Bool {
        (model.isWarmAlive && model.sharedState.isListening) || model.activeHoldInitiated
    }

    /// Full Access granted and containing app is currently live (active capture or foregrounded).
    private var isArmed: Bool {
        model.hasFullAccess && model.isWarmAlive
    }

    /// Containing app is suspended/standby, but a finished dictation is ready in the App Group
    /// container for instant 1-tap insertion.
    private var hasReadyTranscript: Bool {
        model.canInsertReadyTranscript
    }

    private var hasError: Bool {
        model.statusBannerOverride != nil || (model.sharedState.lastError?.isEmpty == false)
    }

    private var statusTone: StatusDot.Tone {
        if !model.hasFullAccess || hasError { return .alert }
        if isActivelyListening { return .live }
        if isTranscribing { return .busy }
        if model.isWarmAlive || hasReadyTranscript { return .ready }
        return .cold
    }

    private var statusHeadline: String {
        if !model.hasFullAccess { return "Full Access needed for offline voice typing" }
        if isActivelyListening { return "Listening" }
        if isTranscribing { return "Transcribing on this iPhone…" }
        if hasReadyTranscript { return "Last dictation ready to insert" }
        if model.isWarmAlive { return "Live · \(model.sharedState.activeEngineName)" }
        return "Resonant app is paused"
    }

    private var statusSecondaryText: String? {
        if let override = model.statusBannerOverride { return override }
        if let err = model.sharedState.lastError, !err.isEmpty { return err }
        let partial = model.sharedState.partialTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !partial.isEmpty { return partial }
        if isActivelyListening { return "Speak naturally. Tap to stop and insert here." }
        if let ready = model.readyTranscriptForInsert, hasReadyTranscript {
            return ready
        }
        if !model.isWarmAlive { return "Start dictating in Resonant › Sync, then switch back to insert" }
        return nil
    }

    private var primaryButtonTitle: String {
        if !model.hasFullAccess { return "Allow Full Access to dictate" }
        if isTranscribing { return "Finishing…" }
        if isActivelyListening { return "Tap to stop & insert" }
        if hasReadyTranscript { return "Insert last dictation" }
        if !model.isWarmAlive { return "Dictate in Resonant app" }
        return "Tap to dictate"
    }

    private var primaryButtonSubtitle: String {
        if !model.hasFullAccess { return "Settings › Keyboards › Resonant Voice" }
        if isTranscribing { return "Applying your synced dictionary" }
        if isActivelyListening { return "Or release, if you’re holding" }
        if hasReadyTranscript { return "1-tap offline paste · synced dictionary applied" }
        if !model.isWarmAlive { return "iOS pauses idle apps — open Resonant › Sync to capture" }
        return "Or hold to talk, release to insert"
    }

    private var triggerBackground: Color {
        if isActivelyListening { return RColor.live }
        if isArmed || hasReadyTranscript { return RColor.fill }
        return KBColor.characterKey
    }

    private var triggerForeground: Color {
        if isActivelyListening { return .white }
        if isArmed || hasReadyTranscript { return RColor.onFill }
        return RColor.ink
    }

    private var triggerBorder: Color {
        isArmed || isActivelyListening || hasReadyTranscript ? .clear : RColor.line2
    }

    // MARK: - Timers

    private func cancelMicGestureTimers() {
        micTouchActive = false
        micHoldRecognized = false
        micHoldTimer?.invalidate()
        micHoldTimer = nil
    }

    private func stopBackspaceTimers() {
        backspaceTouchActive = false
        backspaceHoldTimer?.invalidate()
        backspaceHoldTimer = nil
        backspaceRepeatTimer?.invalidate()
        backspaceRepeatTimer = nil
        backspaceRepeatCount = 0
    }
}

// MARK: - Keyboard palette

/// Key-cap surfaces tuned to sit next to the system keyboard: paper keys on a soft grey deck in
/// light mode, raised slate keys on a deep slate deck in dark mode.
enum KBColor {
    static let background = dynamic(light: 0xE9EAEC, dark: 0x121519)
    static let characterKey = dynamic(light: 0xFFFFFF, dark: 0x2D333B)
    static let functionKey = dynamic(light: 0xD3D5DA, dark: 0x1F242B)
    static let pressedKey = dynamic(light: 0xC6C8CE, dark: 0x3A414A)
    static let keyShadow = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0, alpha: 0.55)
            : UIColor(white: 0, alpha: 0.22)
    })

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            UIColor(rgb: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }
}

/// Physical key cap: 1pt bottom "lip" shadow that collapses on press.
private struct KeyCapStyle: ButtonStyle {
    enum Kind {
        case character
        case function
        case accent
    }

    let kind: Kind
    let height: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: RRadius.key, style: .continuous)
        return configuration.label
            .foregroundStyle(kind == .accent ? RColor.onFill : RColor.ink)
            .frame(height: height)
            .background(fill(pressed: configuration.isPressed), in: shape)
            .shadow(color: KBColor.keyShadow, radius: 0, x: 0, y: configuration.isPressed ? 0 : 1)
            .offset(y: configuration.isPressed ? 1 : 0)
            .contentShape(shape)
    }

    private func fill(pressed: Bool) -> Color {
        switch kind {
        case .character: return pressed ? KBColor.pressedKey : KBColor.characterKey
        case .function: return pressed ? KBColor.characterKey : KBColor.functionKey
        case .accent: return pressed ? RColor.ink2 : RColor.fill
        }
    }
}

/// Status LED: ink when ready, pulsing live red while listening, hollow when asleep.
private struct StatusDot: View {
    enum Tone: Equatable {
        case cold
        case ready
        case live
        case busy
        case alert
    }

    let tone: Tone

    @State private var pulse = false

    var body: some View {
        ZStack {
            if tone == .live {
                Circle()
                    .fill(RColor.live.opacity(0.28))
                    .frame(width: 16, height: 16)
                    .scaleEffect(pulse ? 1 : 0.5)
                    .opacity(pulse ? 0 : 1)
            }
            Circle()
                .fill(fill)
                .frame(width: 8, height: 8)
                .overlay(Circle().strokeBorder(tone == .cold ? RColor.ink3 : .clear, lineWidth: 1.5))
        }
        .frame(width: 16, height: 16)
        .onAppear { restartPulse() }
        .onChange(of: tone) { _, _ in restartPulse() }
        .accessibilityHidden(true)
    }

    private var fill: Color {
        switch tone {
        case .cold: return .clear
        case .ready: return RColor.ink
        case .live: return RColor.live
        case .busy: return RColor.ink3
        case .alert: return RColor.liveText
        }
    }

    private func restartPulse() {
        pulse = false
        guard tone == .live else { return }
        withAnimation(.easeOut(duration: 1.1).repeatForever(autoreverses: false)) {
            pulse = true
        }
    }
}
