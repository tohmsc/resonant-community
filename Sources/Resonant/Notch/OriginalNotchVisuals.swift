import AppKit
import SwiftUI

struct OriginalModeTheme {
    let hue: Double
    let rotationPeriod: Double
    let reactiveMultiplier: Double
    let iconName: String
}

func originalModeTheme(for mode: String) -> OriginalModeTheme? {
    switch mode {
    case "listening":
        return OriginalModeTheme(hue: 0.60, rotationPeriod: 20, reactiveMultiplier: 1.0, iconName: "mic.fill")
    case "processing":
        return OriginalModeTheme(hue: 0.60, rotationPeriod: 10, reactiveMultiplier: 0.2, iconName: "waveform")
    case "memo":
        return OriginalModeTheme(hue: 0.083, rotationPeriod: 30, reactiveMultiplier: 0.8, iconName: "note.text")
    case "command":
        return OriginalModeTheme(hue: 0.74, rotationPeriod: 20, reactiveMultiplier: 1.0, iconName: "point.3.connected.trianglepath.dotted")
    case "error":
        return OriginalModeTheme(hue: 0.0, rotationPeriod: 40, reactiveMultiplier: 0.0, iconName: "xmark.circle.fill")
    case "success":
        return OriginalModeTheme(hue: 0.33, rotationPeriod: 28, reactiveMultiplier: 0.0, iconName: "checkmark.circle.fill")
    case "hotMic":
        return OriginalModeTheme(hue: 0.0, rotationPeriod: 25, reactiveMultiplier: 1.0, iconName: "mic.badge.plus")
    default:
        return nil
    }
}

func originalModeAccentColor(for mode: String) -> Color {
    guard let theme = originalModeTheme(for: mode) else {
        return .white.opacity(0.85)
    }
    return Color(hue: theme.hue, saturation: 0.65, brightness: 0.95)
}

struct OriginalModeIconBadge: View {
    let mode: String
    var size: CGFloat = 10
    var iconSize: CGFloat = 6

    @ViewBuilder
    var body: some View {
        if let theme = originalModeTheme(for: mode) {
            Image(systemName: theme.iconName)
                .font(.system(size: iconSize, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(
                    Circle()
                        .fill(Color.black.opacity(0.65))
                )
        }
    }
}

struct LiveOriginalOrbView: View {
    let mode: String
    let liveMeter: NotchLiveMeterModel?
    var fallbackLevel: CGFloat = 0
    let expression: ExpressionType?
    var customHue: Double? = nil
    var isDimmed: Bool = false

    var body: some View {
        OriginalOrbView(
            mode: mode,
            reactiveLevel: liveMeter.map { CGFloat($0.audioLevel) } ?? fallbackLevel,
            expression: expression,
            customHue: customHue,
            isDimmed: isDimmed
        )
    }
}

struct LiveOriginalWaveformView: View {
    let liveMeter: NotchLiveMeterModel?
    var fallbackLevel: CGFloat? = nil
    let accentColor: NSColor

    var body: some View {
        OriginalWaveformView(
            reactiveLevel: liveMeter.map { CGFloat($0.audioLevel) } ?? fallbackLevel,
            accentColor: accentColor
        )
    }
}

private struct LiveOriginalCompactSpectrumView: View {
    let mode: String
    let liveMeter: NotchLiveMeterModel?
    var fallbackLevel: CGFloat? = nil
    let isProcessing: Bool
    let progress: Double
    var customHue: Double? = nil

    var body: some View {
        let level: CGFloat? = isProcessing ? nil : (liveMeter.map { CGFloat($0.audioLevel) } ?? fallbackLevel)
        OriginalCompactSpectrumView(
            mode: mode,
            reactiveLevel: level,
            isProcessing: isProcessing,
            progress: progress,
            customHue: customHue
        )
    }
}

struct OriginalOrbView: View {
    let mode: String
    let reactiveLevel: CGFloat
    let expression: ExpressionType?
    var customHue: Double? = nil
    var isDimmed: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            TimelineView(.animation(minimumInterval: SystemLoadMonitor.shared.level.animationInterval(1.0 / 15.0), paused: reduceMotion)) { timeline in
                let time = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
                let size = max(1, min(geometry.size.width, geometry.size.height))
                let theme = orbTheme
                let rotationPeriod = originalModeTheme(for: mode)?.rotationPeriod ?? 20
                let angle = (time * (360.0 / rotationPeriod)).truncatingRemainder(dividingBy: 360)
                let effectiveLevel = isDimmed ? 0 : reactiveLevel
                let flare = min(1, pow(max(0, min(1, effectiveLevel)), 0.55) * 1.15 * (originalModeTheme(for: mode)?.reactiveMultiplier ?? 1))

                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                stops: [
                                    .init(color: theme.secondary.opacity(0.46), location: 0),
                                    .init(color: theme.primary.opacity(0.32), location: 0.45),
                                    .init(color: .clear, location: 0.95),
                                ],
                                center: .center,
                                startRadius: 0,
                                endRadius: size * 0.6
                            )
                        )
                        .opacity(Double(flare))

                    ZStack {
                        OriginalConicLayer(color: theme.tertiary, angle: angle, multiplier: 2, centerX: 0.25, centerY: 0.70, transparentStart: 0.20, transparentEnd: 0.80)
                        OriginalConicLayer(color: theme.primary, angle: angle, multiplier: -3, centerX: 0.80, centerY: 0.20, transparentStart: 0.40, transparentEnd: 0.60)
                        OriginalConicLayer(color: theme.secondary, angle: angle, multiplier: 2, centerX: 0.15, centerY: 0.05, transparentStart: 0.10, transparentEnd: 0.90)
                        OriginalConicLayer(color: theme.tertiary, angle: angle, multiplier: -2, centerX: 0.85, centerY: 0.10, transparentStart: 0.20, transparentEnd: 0.80)
                    }
                    .blur(radius: max(size * 0.015, 4))
                    .contrast(1.5 + (flare * 0.3))
                    .saturation(1.1 + (flare * 0.25))

                    OriginalDotLayer(dotSize: max(size * 0.02, 1.0), color: theme.background)
                        .blendMode(.overlay)
                        .opacity(0.32)
                }
                .clipShape(Circle())
                .compositingGroup()
                .drawingGroup()
                .background {
                    // Inner light: content glows from within the black panel,
                    // keyed to the live audio level. Sits outside drawingGroup
                    // so it can bleed past the orb bounds without clipping.
                    Circle()
                        .fill(
                            RadialGradient(
                                stops: [
                                    .init(color: theme.secondary.opacity(0.50), location: 0),
                                    .init(color: theme.primary.opacity(0.16), location: 0.5),
                                    .init(color: .clear, location: 1),
                                ],
                                center: .center,
                                startRadius: 0,
                                endRadius: size * 0.5
                            )
                        )
                        .scaleEffect(2.1)
                        .opacity(Double(flare) * 0.45)
                        .allowsHitTesting(false)
                }
                .shadow(color: theme.secondary.opacity(0.20 + flare * 0.35), radius: max(size * 0.008, 2))
            }
        }
        .opacity(isDimmed ? 0.44 : 1.0)
        .saturation(isDimmed ? 0.35 : 1.0)
        .animation(.easeInOut(duration: isDimmed ? 0.35 : 0.16), value: isDimmed)
    }

    private var orbTheme: (background: Color, primary: Color, secondary: Color, tertiary: Color) {
        let expressionHue: Double? = {
            switch expression {
            case .levelUp, .hotStreak, .achievement:
                return 0.083
            case nil:
                return nil
            }
        }()

        // customHue only applies to dictation modes; error/hotMic keep their semantic colors.
        let isCustomizableMode = (mode == "listening" || mode == "processing")
        let resolvedCustomHue = isCustomizableMode ? customHue : nil

        let baseHue = expressionHue ?? resolvedCustomHue ?? originalModeTheme(for: mode)?.hue ?? 0.57

        return (
            background: Color(hue: baseHue, saturation: 0.08, brightness: 0.99),
            primary: Color(hue: wrappedHue(baseHue - 0.06), saturation: 0.58, brightness: 0.96),
            secondary: Color(hue: wrappedHue(baseHue + 0.02), saturation: 0.48, brightness: 0.99),
            tertiary: Color(hue: wrappedHue(baseHue + 0.10), saturation: 0.54, brightness: 0.94)
        )
    }

    private func wrappedHue(_ hue: Double) -> Double {
        let wrapped = hue.truncatingRemainder(dividingBy: 1.0)
        return wrapped < 0 ? wrapped + 1.0 : wrapped
    }
}

private struct OriginalConicLayer: View {
    let color: Color
    let angle: Double
    let multiplier: Double
    let centerX: CGFloat
    let centerY: CGFloat
    let transparentStart: Double
    let transparentEnd: Double

    var body: some View {
        Circle()
            .fill(
                AngularGradient(
                    gradient: Gradient(stops: [
                        .init(color: color, location: 0),
                        .init(color: .clear, location: transparentStart),
                        .init(color: .clear, location: transparentEnd),
                        .init(color: color, location: 1),
                    ]),
                    center: UnitPoint(x: centerX, y: centerY),
                    startAngle: .degrees(angle * multiplier),
                    endAngle: .degrees((angle * multiplier) + 360)
                )
            )
    }
}

private struct OriginalDotLayer: View {
    let dotSize: CGFloat
    let color: Color

    var body: some View {
        GeometryReader { geometry in
            Canvas { context, canvasSize in
                let step = dotSize * 3
                var y: CGFloat = 0
                while y <= canvasSize.height {
                    var x: CGFloat = 0
                    while x <= canvasSize.width {
                        context.fill(
                            Path(ellipseIn: CGRect(x: x, y: y, width: dotSize, height: dotSize)),
                            with: .color(color)
                        )
                        x += step
                    }
                    y += step
                }
            }
            .blur(radius: dotSize * 0.6)
            .mask {
                RadialGradient(
                    stops: [
                        .init(color: .white, location: 0.08),
                        .init(color: .clear, location: 0.75),
                    ],
                    center: .center,
                    startRadius: 0,
                    endRadius: min(geometry.size.width, geometry.size.height) * 0.5
                )
            }
        }
    }
}

struct OriginalTranscriptPanel: View {
    let title: String
    let statusText: String
    let reactiveLevel: CGFloat?
    var liveMeter: NotchLiveMeterModel? = nil
    let isProcessing: Bool
    let progress: Double
    let mode: String
    let isLocked: Bool
    var micInfo: RecordingMicrophoneInfo? = nil
    var isAudioSilent: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 6) {
                Text(title)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(.white.opacity(0.38))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let micInfo {
                    RecordingMicChip(
                        info: micInfo,
                        isAudioSilent: isAudioSilent,
                        tooltipEdge: .below,
                        display: .glyphUnlessProblem
                    )
                }
                if isLocked {
                    OriginalRecordingLockPill()
                        .fixedSize()
                }
            }

            Spacer(minLength: 10)

            if isProcessing {
                OriginalProcessingBand(progress: progress)
                    .frame(height: 44)
            } else {
                LiveOriginalWaveformView(
                    liveMeter: liveMeter,
                    fallbackLevel: reactiveLevel,
                    accentColor: NSColor(originalModeAccentColor(for: mode))
                )
                .frame(height: 44)
            }

            Spacer(minLength: 10)

            Text(statusText)
                .lineLimit(2)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

private struct OriginalProcessingBand: View {
    let progress: Double

    @State private var beatOffset: CGFloat = -120

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Capsule()
                .fill(Color.white.opacity(0.09))
                .overlay(alignment: .leading) {
                    if progress > 0 {
                        Capsule()
                            .fill(Color.white.opacity(0.88))
                            .frame(maxWidth: max(24, CGFloat(progress) * 340))
                    } else {
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [.clear, .white.opacity(0.85), .clear],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: 120)
                            .offset(x: beatOffset)
                            .onAppear {
                                withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) {
                                    beatOffset = 340
                                }
                            }
                    }
                }
                .frame(height: 6)

            OriginalWaveformView(reactiveLevel: 0.08, accentColor: .white)
                .frame(height: 22)
                .opacity(0.65)
        }
    }
}

struct OriginalWaveformView: View {
    let reactiveLevel: CGFloat?
    let accentColor: NSColor

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let barCount = 32

    var body: some View {
        let level = max(0, reactiveLevel ?? 0)
        let isSilent = level <= 0.005
        let baseColor = Color(nsColor: accentColor).opacity(isSilent ? 0.35 : 1.0)
        let interval = SystemLoadMonitor.shared.level.animationInterval(1.0 / 24.0)

        TimelineView(.animation(minimumInterval: interval, paused: isSilent || reduceMotion)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            Canvas { graphics, size in
                let width = size.width
                let height = size.height
                guard width > 0, height > 0 else { return }
                let spacing = width / CGFloat(barCount * 2)
                let barWidth = spacing
                let baseline = max(height * 0.14, 4)

                for index in 0..<barCount {
                    let amplitude: CGFloat
                    if isSilent {
                        amplitude = 0
                    } else if reduceMotion {
                        amplitude = max(level, 0.12) * 0.9
                    } else {
                        let phase = sin(time * 5.4 + Double(index) * 0.41)
                        let organic = CGFloat((phase + 1) * 0.5)
                        amplitude = max(level, 0.12) * (0.55 + organic * 0.9)
                    }
                    let barHeight = min(height, baseline + amplitude * height * 0.72)
                    let x = CGFloat(index) * (barWidth + spacing)
                    let y = (height - barHeight) * 0.5
                    let rect = CGRect(x: x, y: y, width: barWidth, height: barHeight)
                    let path = Path(roundedRect: rect, cornerRadius: barWidth * 0.5, style: .continuous)
                    graphics.fill(path, with: .color(baseColor))
                }
            }
        }
    }
}

struct NotchIssuePresentation {
    var icon: String
    var title: String
    var detail: String?
    var actionLabel: String?
    var tint: Color
    /// When true the action re-runs the failed dictation's saved audio
    /// instead of deep-linking to settings.
    var performsRetry: Bool = false
}

func notchIssuePresentation(
    message: String,
    subtype: NotchOverlayState.ErrorSubtype?,
    offersRetry: Bool = false
) -> NotchIssuePresentation {
    var presentation = baseNotchIssuePresentation(message: message, subtype: subtype)
    // A surviving failed clip makes "try the words again" the primary action
    // for recognition/model failures — more direct than a settings deep link,
    // unless the active model is still downloading/loading or failed preparation.
    let skipsClipRetry = subtype == .model && (
        DictationModelDownloadGuidance.isWaitingMessage(message)
            || DictationModelDownloadGuidance.parsePreparationFailurePhase(message) != nil
            || message.lowercased().contains("loading")
            || message.lowercased().contains("preparing")
    )
    if offersRetry, subtype == .transcription || (subtype == .model && !skipsClipRetry) {
        presentation.actionLabel = "Retry"
        presentation.performsRetry = true
    }
    return presentation
}

private func baseNotchIssuePresentation(
    message: String,
    subtype: NotchOverlayState.ErrorSubtype?
) -> NotchIssuePresentation {
    let lowered = message.lowercased()

    // Exact microphone guidance first: a device name inside the message must
    // not be matched by the keyword checks below.
    if subtype == .microphone, DictationMicrophoneGuidance.isPermissionGuidance(message) {
        return NotchIssuePresentation(
            icon: "lock.shield.fill",
            title: "Turn on Resonant under Microphone",
            detail: "Open System Settings › Privacy & Security › Microphone and switch Resonant on.",
            actionLabel: "Open Settings",
            tint: .red.opacity(0.88)
        )
    }

    if subtype == .microphone,
       let deviceName = DictationMicrophoneGuidance.silentMicrophoneDeviceName(in: message) {
        return NotchIssuePresentation(
            icon: "mic.slash.fill",
            title: "No sound from \(deviceName)",
            detail: "Check it isn't muted, or choose a different microphone.",
            actionLabel: "Change Mic",
            tint: .orange.opacity(0.95)
        )
    }

    if subtype == .microphone, DictationMicrophoneGuidance.isNoInputDevice(message) {
        return NotchIssuePresentation(
            icon: "mic.slash.fill",
            title: "No microphone found",
            detail: "Connect a microphone or headset, then choose it in Settings.",
            actionLabel: "Choose Mic",
            tint: .orange.opacity(0.95)
        )
    }

    if subtype == .model || lowered.contains("model") {
        if let downloading = DictationModelDownloadGuidance.parseDownloading(message) {
            return NotchIssuePresentation(
                icon: "arrow.down.circle.fill",
                title: DictationModelDownloadGuidance.notchTitle(for: downloading),
                detail: DictationModelDownloadGuidance.notchDetail(for: downloading),
                actionLabel: "Models",
                tint: .blue.opacity(0.9)
            )
        }
        if let loading = DictationModelDownloadGuidance.parseLoading(message) {
            return NotchIssuePresentation(
                icon: "cpu",
                title: DictationModelDownloadGuidance.loadingNotchTitle(for: loading),
                detail: DictationModelDownloadGuidance.loadingNotchDetail(for: loading),
                actionLabel: nil,
                tint: .blue.opacity(0.9)
            )
        }
        if let failedPhase = DictationModelDownloadGuidance.parsePreparationFailurePhase(message) {
            return NotchIssuePresentation(
                icon: "exclamationmark.triangle.fill",
                title: failedPhase == .download ? "Model download failed" : "Model couldn't finish setup",
                detail: "Open Speech Models to try again.",
                actionLabel: "Models",
                tint: .red.opacity(0.88)
            )
        }
        let isLoading = lowered.contains("loading") || lowered.contains("preparing")
        return NotchIssuePresentation(
            icon: "cpu",
            title: isLoading ? "Loading local model" : "Model not ready",
            detail: isLoading ? "Dictation will work as soon as it is ready." : "Open Speech Models or retry in a moment.",
            actionLabel: isLoading ? nil : "Models",
            tint: .blue.opacity(0.9)
        )
    }

    if subtype == .paste {
        let isStale = lowered.contains("expired") || lowered.contains("re-add")
        let needsAccessibility = lowered.contains("accessibility")
        let copiedFallback = lowered.contains("copied to clipboard")
        if isStale {
            return NotchIssuePresentation(
                icon: "lock.shield.fill",
                title: copiedFallback ? "Copied — ⌘V to paste" : "Can't auto-paste",
                detail: "Remove Resonant from Accessibility, then re-add it from Applications.",
                actionLabel: "Open Settings",
                tint: copiedFallback ? .orange.opacity(0.95) : .red.opacity(0.88)
            )
        }
        if needsAccessibility {
            return NotchIssuePresentation(
                icon: "lock.shield.fill",
                title: copiedFallback ? "Copied — ⌘V to paste" : "Can't auto-paste",
                detail: "Enable Resonant in Accessibility settings to auto-paste.",
                actionLabel: "Open Settings",
                tint: copiedFallback ? .orange.opacity(0.95) : .red.opacity(0.88)
            )
        }
        return NotchIssuePresentation(
            icon: "doc.on.clipboard",
            title: copiedFallback ? "Copied — ⌘V to paste" : "Can't auto-paste",
            detail: message,
            actionLabel: nil,
            tint: copiedFallback ? .orange.opacity(0.95) : .red.opacity(0.88)
        )
    }

    if subtype == .transcription && (lowered.contains("no speech") || lowered.contains("too brief")) {
        let detail: String
        if let range = message.range(of: " from ", options: .caseInsensitive) {
            let micName = String(message[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            detail = "Check \(micName), then try again."
        } else {
            detail = "Check the selected microphone and try again."
        }

        return NotchIssuePresentation(
            icon: "waveform.badge.magnifyingglass",
            title: "No speech detected",
            detail: detail,
            actionLabel: "Check Mic",
            tint: .orange.opacity(0.95)
        )
    }

    if subtype == .transcription && lowered.contains("speech was detected") && lowered.contains("no text") {
        return NotchIssuePresentation(
            icon: "waveform.badge.magnifyingglass",
            title: "Transcription missed speech",
            detail: "Try again, or check the selected model and language if this repeats.",
            actionLabel: "Settings",
            tint: .orange.opacity(0.95)
        )
    }

    if subtype == .microphone || lowered.contains("permission") || lowered.contains("privacy") {
        if lowered.contains("enable")
            || lowered.contains("permission")
            || lowered.contains("privacy")
            || lowered.contains("microphone access") {
            return NotchIssuePresentation(
                icon: "lock.shield.fill",
                title: "Microphone access needed",
                detail: "Allow Resonant in System Settings, then try again.",
                actionLabel: "Open Settings",
                tint: .red.opacity(0.88)
            )
        }

        return NotchIssuePresentation(
            icon: "mic.slash.fill",
            title: "Microphone unavailable",
            detail: "Check the selected input device and try again.",
            actionLabel: "Check Mic",
            tint: .orange.opacity(0.95)
        )
    }

    if subtype == .meetingSystemAudio {
        return NotchIssuePresentation(
            icon: "speaker.slash.fill",
            title: message,
            detail: "Allow System Audio Recording in System Settings.",
            actionLabel: "Open Settings",
            tint: .orange.opacity(0.95)
        )
    }

    return NotchIssuePresentation(
        icon: "exclamationmark.triangle.fill",
        title: message,
        detail: "Retry, or open Dictation settings if this keeps happening.",
        actionLabel: "Settings",
        tint: .red.opacity(0.88)
    )
}

/// Unified minimal strip for all expanded-notch states (listening, processing,
/// error, hot mic).  One component, different animation states.
struct MinimalStrip: View {
    @Environment(AppState.self) private var appState

    let mode: String
    let reactiveLevel: CGFloat?
    var liveMeter: NotchLiveMeterModel? = nil
    let isProcessing: Bool
    let progress: Double
    let statusText: String
    let isLocked: Bool
    let isError: Bool
    let errorMessage: String?
    let errorSubtype: NotchOverlayState.ErrorSubtype?
    let notice: NotchOverlayState.Notice?
    let isHotMic: Bool
    let hotMicLiveText: String?
    let recordingLiveText: String?
    var recordingHint: String? = nil
    var recordingSelectionLabel: String? = nil
    /// "Holding fn · release to paste" / "Hands-free · tap fn to stop".
    var recordingHold: String? = nil
    /// The hotkey's name inside `recordingHold`, drawn as a keycap.
    var recordingHotkey: String? = nil
    var recordingMicInfo: RecordingMicrophoneInfo? = nil
    var isAudioSilent: Bool = false
    let closedNotchSize: CGSize

    var body: some View {
        let sideWidth = NotchSizes.minimalStripSideWidth(for: closedNotchSize.height)
        let orbSize = max(18, sideWidth - 4)
        let isNotice = notice != nil
        let visualMode = isHotMic ? "hotMic" : mode
        let isCommandListening = mode == "command" && !isProcessing && recordingHold != nil
        let metaLine: String? = (mode == "listening" || mode == "memo" || isCommandListening) && !isError && !isNotice && !isHotMic ? recordingHold : nil
        let belowRow = Self.belowNotchRow(
            mode: mode,
            statusText: statusText,
            isError: isError,
            hasNotice: isNotice,
            isHotMic: isHotMic,
            hotMicLiveText: hotMicLiveText,
            recordingLiveText: recordingLiveText,
            recordingHint: recordingHint,
            recordingSelectionLabel: recordingSelectionLabel
        )
        let resolvedRow = resolvedBelowNotchRow(
            isCommandListening: isCommandListening,
            belowRow: belowRow
        )
        let textRow = resolvedRow?.text
        let isHintRow = resolvedRow?.isHint == true
        let isSelectionBadgeRow = resolvedRow?.isSelectionBadge == true

        VStack(spacing: 0) {
            // Top row: non-text controls flanking the hardware notch.
            if !isError && !isNotice {
                HStack(spacing: 0) {
                    ZStack(alignment: .bottomTrailing) {
                        LiveOriginalOrbView(
                            mode: visualMode,
                            liveMeter: isProcessing ? nil : liveMeter,
                            fallbackLevel: reactiveLevel ?? 0,
                            expression: nil,
                            customHue: appState.settingsManager.dictationOrbHue,
                            isDimmed: isAudioSilent && !isProcessing
                        )
                        .frame(width: orbSize, height: orbSize)

                        Group {
                            if isHotMic {
                                HotMicRecordingDot()
                            } else if isLocked {
                                OriginalRecordingLockBadge()
                            } else if originalModeTheme(for: mode) != nil {
                                OriginalModeIconBadge(mode: mode)
                            }
                        }
                        .offset(x: 1, y: 1)
                    }
                    .frame(width: sideWidth, height: orbSize, alignment: .center)

                    Spacer(minLength: 0)

                    if mode == "success" {
                        Spacer(minLength: 0)
                            .frame(width: sideWidth, height: orbSize, alignment: .center)
                    } else {
                        LiveOriginalCompactSpectrumView(
                            mode: visualMode,
                            liveMeter: isProcessing ? nil : liveMeter,
                            fallbackLevel: reactiveLevel,
                            isProcessing: isProcessing,
                            progress: progress,
                            customHue: appState.settingsManager.dictationOrbHue
                        )
                        .frame(width: sideWidth, height: orbSize, alignment: .center)
                        .opacity(isAudioSilent && !isProcessing ? 0.42 : 1.0)
                        .animation(.easeInOut(duration: isAudioSilent ? 0.35 : 0.16), value: isAudioSilent)
                    }
                }
                .frame(height: closedNotchSize.height)
                .transition(.opacity)
                .animation(.easeOut(duration: 0.2), value: isError)
            }

            if let notice {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: notice.icon)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(notice.icon == "checkmark.circle.fill" ? Color.green.opacity(0.9) : Color.blue.opacity(0.9))
                        .frame(width: 18)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(notice.title)
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.88)

                        if let detail = notice.detail {
                            Text(detail)
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .foregroundStyle(.white.opacity(0.68))
                                .lineLimit(2)
                                .minimumScaleFactor(0.86)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Spacer(minLength: 8)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, closedNotchSize.height + 4)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
                .transition(.opacity)
                .animation(.easeOut(duration: 0.25).delay(0.15), value: isNotice)
            }

            if textRow != nil || metaLine != nil {
                VStack(alignment: .leading, spacing: 3) {
                    if let textRow {
                        HStack(spacing: 6) {
                            if isHintRow {
                                Image(systemName: textRow.localizedCaseInsensitiveContains("no voice") ? "mic.slash.fill" : "exclamationmark.triangle.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.orange.opacity(0.95))
                            } else if isSelectionBadgeRow {
                                Image(systemName: "text.cursor")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(Color(red: 0.45, green: 0.72, blue: 1.0).opacity(0.95))
                            }
                            Text(textRow)
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .foregroundStyle(
                                    isHintRow
                                        ? .orange.opacity(0.95)
                                        : (isSelectionBadgeRow
                                            ? Color(red: 0.76, green: 0.89, blue: 1.0).opacity(0.95)
                                            : .white.opacity(0.72))
                                )
                                .lineLimit(2)
                                .minimumScaleFactor(0.86)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: mode == "success" ? .center : .leading)
                    }
                    if let metaLine {
                        RecordingMetaLine(
                            hold: metaLine,
                            hotkey: recordingHotkey,
                            micInfo: recordingMicInfo,
                            isAudioSilent: isAudioSilent,
                            tooltipEdge: .below,
                            micDisplay: .glyphUnlessProblem,
                            micHasProblem: isHintRow
                        )
                    }
                }
                .padding(.top, 4)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                // Matches NotchCoordinator's height: one more line when words sit above the hold line.
                .frame(
                    maxWidth: .infinity,
                    minHeight: NotchSizes.minimalTextRowHeight + (textRow != nil && metaLine != nil ? NotchSizes.recordingMetaLineHeight : 0),
                    alignment: .center
                )
                .background(isHintRow ? Color.orange.opacity(0.08) : Color.white.opacity(0.035))
                .transition(.opacity)
                .animation(.easeOut(duration: 0.25).delay(0.15), value: textRow)
            }

            // Error row — title and guidance below the hardware notch.
            if let issue = errorIssue {
                let pasteRecovery: PasteRecoveryContext? = (errorSubtype == .paste)
                    ? appState.notchCoordinator.activePasteRecovery
                    : nil
                let titleText = pasteRecovery?.headline ?? issue.title
                let detailText = pasteRecovery?.detailLine ?? issue.detail

                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: issue.icon)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(issue.tint)
                        .frame(width: 18)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(titleText)
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.88)

                        if let detail = detailText {
                            Text(detail)
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .foregroundStyle(.white.opacity(0.68))
                                .lineLimit(2)
                                .minimumScaleFactor(0.86)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        if let pasteRecovery {
                            Button {
                                appState.copyActivePasteRecovery()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: pasteRecovery.didUserExplicitlyCopy ? "checkmark" : "doc.on.clipboard")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text(pasteRecovery.didUserExplicitlyCopy ? "Copied" : "Copy")
                                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                                }
                                .foregroundStyle(.white.opacity(0.92))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .contentShape(Capsule(style: .continuous))
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(Color.white.opacity(0.12))
                                )
                            }
                            .buttonStyle(.plain)
                        }

                        if let actionLabel = issue.actionLabel {
                            Button {
                                performIssueAction(issue)
                            } label: {
                                Text(actionLabel)
                                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .contentShape(Capsule(style: .continuous))
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(Color.white.opacity(0.12))
                                    )
                            }
                            .buttonStyle(.plain)
                        }

                        if pasteRecovery != nil {
                            Button {
                                appState.dismissPasteRecovery()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.75))
                                    .frame(width: 22, height: 22)
                                    .contentShape(Circle())
                                    .background(Circle().fill(Color.white.opacity(0.10)))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Dismiss")
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, closedNotchSize.height + 4)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
                .transition(.opacity)
                .animation(.easeOut(duration: 0.25).delay(0.15), value: isError)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(NotchMotion.animation, value: isError)
        .animation(NotchMotion.animation, value: isNotice)
        .animation(NotchMotion.animation, value: textRow)
        .animation(NotchMotion.animation, value: isHotMic)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(noticeAccessibilityLabel ?? (isError ? (errorMessage ?? statusText) : accessibilityStatus(metaLine: metaLine)))
        // `children: .ignore` collapses the strip into one element, which would
        // otherwise hide the error card's button from VoiceOver entirely.
        .modifier(NotchIssueActionAccessibility(issue: errorIssue) { issue in
            performIssueAction(issue)
        })
    }

    /// statusText already carries the hold/mic line when no words are showing;
    /// add it after the words when they are.
    private func accessibilityStatus(metaLine: String?) -> String {
        guard let metaLine, !statusText.hasPrefix(metaLine) else {
            return RecordingKeycapTokenizer.spokenLabel(for: statusText)
        }
        let micLabel = recordingMicInfo?.name
        let spokenMeta = RecordingKeycapTokenizer.spokenLabel(for: metaLine)
        return ([RecordingKeycapTokenizer.spokenLabel(for: statusText), spokenMeta] + [micLabel].compactMap { $0 })
            .joined(separator: ". ")
    }

    private func resolvedBelowNotchRow(
        isCommandListening: Bool,
        belowRow: BelowNotchRow?
    ) -> BelowNotchRow? {
        guard isCommandListening else { return belowRow }
        if let trimmedLiveText = recordingLiveText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedLiveText.isEmpty {
            return BelowNotchRow(text: trimmedLiveText, isHint: false)
        }
        if let trimmedHint = recordingHint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedHint.isEmpty {
            return BelowNotchRow(text: trimmedHint, isHint: true)
        }
        let trimmedStatus = statusText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedStatus.isEmpty, trimmedStatus != "Listening for command..." {
            return BelowNotchRow(text: trimmedStatus, isHint: true)
        }
        return nil
    }

    private var errorIssue: NotchIssuePresentation? {
        guard isError, let errorMessage else { return nil }
        return notchIssuePresentation(
            message: errorMessage,
            subtype: errorSubtype,
            offersRetry: appState.canRetryLastFailedDictation
        )
    }

    private func performIssueAction(_ issue: NotchIssuePresentation) {
        if issue.performsRetry {
            let appState = appState
            Task { @MainActor in
                await appState.retryLastFailedDictation()
            }
        } else {
            errorFixAction()
        }
    }

    struct BelowNotchRow: Equatable {
        let text: String
        let isHint: Bool
        var isSelectionBadge: Bool = false
    }

    static func belowNotchRow(
        mode: String,
        statusText: String,
        isError: Bool,
        hasNotice: Bool,
        isHotMic: Bool,
        hotMicLiveText: String?,
        recordingLiveText: String?,
        recordingHint: String?,
        recordingSelectionLabel: String? = nil
    ) -> BelowNotchRow? {
        guard !isError, !hasNotice else { return nil }

        if mode == "command" {
            return BelowNotchRow(text: "Agent command - \(statusText)", isHint: false)
        }

        if isHotMic,
           let hotMicLiveText,
           !hotMicLiveText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return BelowNotchRow(text: hotMicLiveText, isHint: false)
        }

        // Live transcript preview — the words appear as the user speaks (dictation and memo).
        if (mode == "listening" || mode == "memo"),
           let recordingLiveText = recordingLiveText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !recordingLiveText.isEmpty {
            return BelowNotchRow(text: recordingLiveText, isHint: false)
        }

        // Live microphone warnings (e.g. "No voice yet. Check Yeti Stereo Microphone.")
        // must surface during recording instead of waiting until the user stops talking.
        if (mode == "listening" || mode == "memo"),
           let recordingHint = recordingHint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !recordingHint.isEmpty {
            return BelowNotchRow(text: recordingHint, isHint: true)
        }

        if mode == "listening",
           let selectionLabel = recordingSelectionLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !selectionLabel.isEmpty {
            return BelowNotchRow(text: selectionLabel, isHint: false, isSelectionBadge: true)
        }

        if mode == "success" {
            return BelowNotchRow(text: statusText, isHint: false)
        }

        return nil
    }

    private var noticeAccessibilityLabel: String? {
        guard let notice else { return nil }
        return [notice.title, notice.detail]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ". ")
    }

    private func errorFixAction() {
        appState.performNotchIssueFix(message: errorMessage ?? "", subtype: errorSubtype)
    }
}

enum RecordingKeycapSegment: Equatable, Sendable {
    case text(String)
    case keycap(String)
}

enum RecordingKeycapTokenizer {
    private static let modifierGlyphs: Set<String> = ["⌃", "⇧"]

    static func spokenLabel(for hold: String) -> String {
        hold
            .replacingOccurrences(of: "⌃", with: "Control")
            .replacingOccurrences(of: "⇧", with: "Shift")
    }

    static func tokenize(_ hold: String, hotkey: String?) -> [RecordingKeycapSegment] {
        let words = hold.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return [] }

        let hotkeyWords: [String] = hotkey?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init) ?? []

        var segments: [RecordingKeycapSegment] = []
        var bufferedWords: [String] = []

        func flushText() {
            guard !bufferedWords.isEmpty else { return }
            segments.append(.text(bufferedWords.joined(separator: " ")))
            bufferedWords.removeAll(keepingCapacity: true)
        }

        var index = 0
        while index < words.count {
            if !hotkeyWords.isEmpty,
               index + hotkeyWords.count <= words.count,
               Array(words[index..<(index + hotkeyWords.count)]) == hotkeyWords {
                flushText()
                segments.append(.keycap(hotkeyWords.joined(separator: " ")))
                index += hotkeyWords.count
                continue
            }

            let word = words[index]
            if word == "fn" || word == "FN" || modifierGlyphs.contains(word) {
                flushText()
                segments.append(.keycap(word))
            } else {
                bufferedWords.append(word)
            }
            index += 1
        }

        flushText()
        return segments
    }
}

/// Which side of its anchor a floating tooltip prefers. It flips to the
/// opposite side only when the preferred one would run off the screen.
enum FloatingTooltipEdge: Equatable, Sendable {
    case above
    case below
    /// Beside the anchor, vertically centred: for indicators on a screen's
    /// left or right edge, where above/below would cover the indicator's column.
    case left
    case right
}

/// Where a floating tooltip card goes (pure, unit-tested). All rects are in
/// AppKit screen coordinates (origin bottom-left).
enum FloatingTooltipPlacement {
    static let anchorGap: CGFloat = 6

    /// The card's origin: on `edge` of `anchor`, `gap` away, centred on the
    /// anchor along the other axis, flipped when the preferred side doesn't
    /// fit, and always clamped inside `clampRect` so it is never clipped.
    static func cardOrigin(
        cardSize: CGSize,
        anchor: CGRect,
        edge: FloatingTooltipEdge,
        clampRect: CGRect,
        gap: CGFloat = anchorGap
    ) -> CGPoint {
        let maxX = max(clampRect.minX, clampRect.maxX - cardSize.width)
        let maxY = max(clampRect.minY, clampRect.maxY - cardSize.height)
        func clampX(_ x: CGFloat) -> CGFloat { min(max(x, clampRect.minX), maxX) }
        func clampY(_ y: CGFloat) -> CGFloat { min(max(y, clampRect.minY), maxY) }

        switch edge {
        case .above, .below:
            let x = clampX(round(anchor.midX - cardSize.width / 2))
            let aboveY = round(anchor.maxY + gap)
            let belowY = round(anchor.minY - gap - cardSize.height)
            let fitsAbove = aboveY + cardSize.height <= clampRect.maxY
            let fitsBelow = belowY >= clampRect.minY
            let y: CGFloat
            if edge == .above {
                y = (fitsAbove || !fitsBelow) ? aboveY : belowY
            } else {
                y = (fitsBelow || !fitsAbove) ? belowY : aboveY
            }
            return CGPoint(x: x, y: clampY(y))
        case .left, .right:
            let y = clampY(round(anchor.midY - cardSize.height / 2))
            let rightX = round(anchor.maxX + gap)
            let leftX = round(anchor.minX - gap - cardSize.width)
            let fitsRight = rightX + cardSize.width <= clampRect.maxX
            let fitsLeft = leftX >= clampRect.minX
            let x: CGFloat
            if edge == .right {
                x = (fitsRight || !fitsLeft) ? rightX : leftX
            } else {
                x = (fitsLeft || !fitsRight) ? leftX : rightX
            }
            return CGPoint(x: clampX(x), y: y)
        }
    }
}

struct DarkHudMaterialBackground: NSViewRepresentable {
    var cornerRadius: CGFloat? = nil

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        applyCornerRadius(to: view)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        applyCornerRadius(to: nsView)
    }

    private func applyCornerRadius(to view: NSVisualEffectView) {
        guard let cornerRadius else { return }
        view.wantsLayer = true
        view.layer?.cornerRadius = cornerRadius
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
    }
}

/// How much of the mic chip shows its name.
enum MicChipDisplay: Equatable, Sendable {
    /// Glyph and short name, always.
    case name
    /// Glyph and short name at the start of a recording (and whenever the mic
    /// changes), then the glyph alone. A fallback mic keeps its name.
    case revealThenCollapse
    /// Glyph only; the name lives in the hover tooltip.
    case glyph
    /// The notch's rule: the glyph, with the name in the instant hover
    /// tooltip; the name moves inside the chip only while there's a problem
    /// (a fallback mic, or a live mic warning). See `MicChipDisplay.showsName`.
    case glyphUnlessProblem

    /// Whether the chip spells out the mic's name (pure, unit-tested).
    func showsName(isRevealed: Bool, isFallback: Bool, hasProblem: Bool) -> Bool {
        switch self {
        case .name: true
        case .glyph: false
        case .revealThenCollapse: isRevealed || isFallback
        case .glyphUnlessProblem: isFallback || hasProblem
        }
    }
}

/// Which mic is recording: a mic glyph and a short device name, capped so a
/// long name can't stretch its strip. A fallback tints the glyph orange.
/// Hovering shows the compact mic card at once.
struct RecordingMicChip: View {
    let info: RecordingMicrophoneInfo
    var isAudioSilent: Bool = false
    var tooltipEdge: FloatingTooltipEdge = .below
    var display: MicChipDisplay = .name
    /// A live mic warning is showing (e.g. "No voice yet"): `.glyphUnlessProblem` names the mic.
    var hasProblem: Bool = false
    var maxNameWidth: CGFloat = 120

    static let revealDuration: Duration = .milliseconds(2400)

    @MainActor
    private static var lastRevealedMicName: String?

    @MainActor
    static func shouldRevealInitially(
        display: MicChipDisplay,
        info: RecordingMicrophoneInfo
    ) -> Bool {
        guard display == .revealThenCollapse else { return true }
        if info.isFallback { return true }
        return lastRevealedMicName != info.name
    }

    #if DEBUG
    @MainActor
    static func resetRevealMemory() {
        lastRevealedMicName = nil
    }

    @MainActor
    static func markRevealedForTesting(_ name: String) {
        lastRevealedMicName = name
    }
    #endif

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Set by the pill and the notch around their chips.
    @Environment(RecordingNoiseWarning.self) private var noiseWarning: RecordingNoiseWarning?

    @State private var isHovered = false
    @State private var anchorScreenRect: CGRect = .zero
    @State private var isTooltipVisible = false
    @State private var allowsNameTransition = false
    @State private var isRevealed: Bool
    @State private var hoverToken = UUID()

    @MainActor
    init(
        info: RecordingMicrophoneInfo,
        isAudioSilent: Bool = false,
        tooltipEdge: FloatingTooltipEdge = .below,
        display: MicChipDisplay = .name,
        hasProblem: Bool = false,
        maxNameWidth: CGFloat = 120
    ) {
        self.info = info
        self.isAudioSilent = isAudioSilent
        self.tooltipEdge = tooltipEdge
        self.display = display
        self.hasProblem = hasProblem
        self.maxNameWidth = maxNameWidth
        _isRevealed = State(initialValue: Self.shouldRevealInitially(display: display, info: info))
    }

    private var showsName: Bool {
        display.showsName(isRevealed: isRevealed, isFallback: info.isFallback, hasProblem: hasProblem)
    }

    private var isNoisy: Bool { noiseWarning?.isActive == true }

    private var micGlyphStyle: Color {
        if MicSwitcherPolicy.glyphIsWarning(info) {
            return Color.orange.opacity(isAudioSilent ? 0.55 : 1)
        }
        return .white.opacity(isAudioSilent ? 0.32 : 0.62)
    }

    private var collapseAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.3, bounce: 0)
    }

    var body: some View {
        let nameTransition: AnyTransition = reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .opacity.combined(with: .move(edge: .top)),
                removal: .opacity.combined(with: .move(edge: .bottom))
            )
        let nameAnimation: Animation = reduceMotion
            ? .easeOut(duration: 0.18)
            : .spring(response: 0.28, dampingFraction: 0.9)
        let collapseTransition: AnyTransition = reduceMotion
            ? .opacity
            : .opacity.combined(with: .scale(scale: 0.9, anchor: .leading))

        HStack(spacing: 4) {
            // A fallback mic gets one quiet cue: an orange glyph (no dot).
            RecordingNoiseGlyph(
                symbolName: "mic.fill",
                ink: micGlyphStyle,
                tint: .orange,
                isNoisy: isNoisy && !MicSwitcherPolicy.glyphIsWarning(info)
            )
            .font(.system(size: 10, weight: .semibold))

            if showsName {
                ZStack(alignment: .leading) {
                    Text(MicLabelFormatter.compactName(info.name))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .id(info.name)
                        .transition(allowsNameTransition ? nameTransition : .identity)
                }
                .frame(maxWidth: maxNameWidth, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(isAudioSilent ? .white.opacity(0.46) : .white.opacity(0.76))
                .clipped()
                .transition(collapseTransition)
            }
        }
        .font(.system(size: 10, weight: .medium))
        .padding(.horizontal, showsName ? 6.5 : 4.5)
        .padding(.vertical, 2.5)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.white.opacity(isHovered ? 0.13 : 0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.white.opacity(isHovered ? 0.24 : 0.11), lineWidth: 0.5)
        )
        .overlay {
            AlwaysActiveHoverOverlay { hovering, screenRect in
                if hovering {
                    anchorScreenRect = screenRect
                }
                isHovered = hovering
                // Tooltips show at once: no hover delay, no fade-in.
                if hovering {
                    showTooltip(for: info)
                } else {
                    hideTooltip()
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(isNoisy ? "\(info.tooltip). \(RecordingNoiseCopy.title)" : info.tooltip)
        .accessibilityAction(named: "Change microphone") {
            MicSwitcherPopoverController.shared.openPicker(
                info,
                anchorScreenRect: anchorScreenRect,
                edge: tooltipEdge,
                owner: hoverToken
            )
        }
        .animation(allowsNameTransition ? nameAnimation : nil, value: info.name)
        .animation(.easeOut(duration: 0.15), value: isHovered)
        .animation(.easeInOut(duration: isAudioSilent ? 0.35 : 0.16), value: isAudioSilent)
        .task(id: info.name) {
            guard display == .revealThenCollapse else { return }
            if !Self.shouldRevealInitially(display: display, info: info) {
                isRevealed = false
                return
            }
            if !info.isFallback {
                Self.lastRevealedMicName = info.name
            }
            if !isRevealed {
                withAnimation(collapseAnimation) { isRevealed = true }
            }
            try? await Task.sleep(for: Self.revealDuration)
            guard !Task.isCancelled else { return }
            withAnimation(collapseAnimation) { isRevealed = false }
        }
        .onChange(of: info.name) { _, _ in
            allowsNameTransition = true
        }
        .onChange(of: info) { _, newInfo in
            // The card can stay open after the pointer left the chip (it moved
            // onto the card); `update` ignores cards this chip doesn't own.
            MicSwitcherPopoverController.shared.update(newInfo, owner: hoverToken)
        }
        .onDisappear {
            isHovered = false
            allowsNameTransition = false
            hideTooltip()
            // An open picker belongs to this chip; it goes with it.
            MicSwitcherPopoverController.shared.ownerDisappeared(hoverToken)
        }
    }

    /// The compact mic card: the name and a picker chevron, at once.
    private func showTooltip(for info: RecordingMicrophoneInfo) {
        guard !anchorScreenRect.isEmpty else { return }
        isTooltipVisible = true
        MicSwitcherPopoverController.shared.beginHover(
            info,
            anchorScreenRect: anchorScreenRect,
            edge: tooltipEdge,
            owner: hoverToken
        )
    }

    private func hideTooltip() {
        isTooltipVisible = false
        MicSwitcherPopoverController.shared.endHover(owner: hoverToken)
    }
}

struct AlwaysActiveHoverOverlay: NSViewRepresentable {
    var onHoverStateChanged: (Bool, CGRect) -> Void

    func makeNSView(context: Context) -> AlwaysActiveHoverNSView {
        let view = AlwaysActiveHoverNSView()
        view.onHoverStateChanged = onHoverStateChanged
        return view
    }

    func updateNSView(_ nsView: AlwaysActiveHoverNSView, context: Context) {
        nsView.onHoverStateChanged = onHoverStateChanged
    }
}

final class AlwaysActiveHoverNSView: NSView {
    var onHoverStateChanged: ((Bool, CGRect) -> Void)?

    private var trackingArea: NSTrackingArea?
    private var isHovered = false

    #if DEBUG
    func debugSetHovered(_ hovered: Bool) {
        isHovered = hovered
    }
    #endif

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, isHovered {
            isHovered = false
            onHoverStateChanged?(false, .zero)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isHovered, let window else { return }
        isHovered = true
        let rect = window.convertToScreen(convert(bounds, to: nil))
        onHoverStateChanged?(true, rect)
    }

    override func mouseExited(with event: NSEvent) {
        guard isHovered else { return }
        isHovered = false
        onHoverStateChanged?(false, .zero)
    }
}

@MainActor
final class FloatingTooltipPresenter {
    static let shared = FloatingTooltipPresenter()

    private final class FloatingTooltipPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private struct TooltipPanelContentView: View {
        let title: String
        let subtitle: String?
        let isFallback: Bool
        let maxCardWidth: CGFloat
        let shadowBleed: CGFloat

        var body: some View {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(isFallback ? Color.orange.opacity(0.92) : Color.white.opacity(0.68))
                        .lineLimit(3)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: maxCardWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                ZStack {
                    DarkHudMaterialBackground()
                    Color.black.opacity(0.42)
                }
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .compositingGroup()
                .shadow(color: .black.opacity(0.30), radius: 8, y: 3)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
            }
            .environment(\.colorScheme, .dark)
            .padding(shadowBleed)
        }
    }

    private static let maxCardWidth: CGFloat = 280
    private static let shadowBleed: CGFloat = 10
    private static let anchorGap: CGFloat = FloatingTooltipPlacement.anchorGap

    private var panel: FloatingTooltipPanel?
    private var hostingController: NSHostingController<TooltipPanelContentView>?
    private var activeToken: UUID?

    private init() {}

    func show(
        title: String,
        subtitle: String?,
        isFallback: Bool,
        anchorScreenRect: CGRect,
        preferredEdge: FloatingTooltipEdge,
        token: UUID
    ) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, !anchorScreenRect.isEmpty else { return }

        let trimmedSubtitle = subtitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSubtitle = (trimmedSubtitle?.isEmpty == false) ? trimmedSubtitle : nil

        let panel = ensurePanel()
        let contentView = TooltipPanelContentView(
            title: trimmedTitle,
            subtitle: resolvedSubtitle,
            isFallback: isFallback,
            maxCardWidth: Self.maxCardWidth,
            shadowBleed: Self.shadowBleed
        )

        let controller: NSHostingController<TooltipPanelContentView>
        if let existing = hostingController {
            existing.rootView = contentView
            controller = existing
        } else {
            let created = NSHostingController(rootView: contentView)
            created.sizingOptions = []
            created.view.autoresizingMask = [.width, .height]
            panel.contentView = created.view
            self.hostingController = created
            controller = created
        }

        let maxPanelWidth = Self.maxCardWidth + Self.shadowBleed * 2
        let fitted = controller.sizeThatFits(in: CGSize(width: maxPanelWidth, height: 600))
        let panelSize = CGSize(
            width: min(ceil(fitted.width), maxPanelWidth),
            height: ceil(fitted.height)
        )
        let cardSize = CGSize(
            width: max(0, panelSize.width - Self.shadowBleed * 2),
            height: max(0, panelSize.height - Self.shadowBleed * 2)
        )

        let targetScreen = NSScreen.screens.first(where: {
            $0.frame.contains(CGPoint(x: anchorScreenRect.midX, y: anchorScreenRect.midY))
        }) ?? NSScreen.screens.first(where: {
            $0.frame.intersects(anchorScreenRect)
        }) ?? NSScreen.main ?? NSScreen.screens.first

        let clampRect = (targetScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900))
            .insetBy(dx: 8, dy: 8)

        let cardOrigin = FloatingTooltipPlacement.cardOrigin(
            cardSize: cardSize,
            anchor: anchorScreenRect,
            edge: preferredEdge,
            clampRect: clampRect,
            gap: Self.anchorGap
        )

        let panelOrigin = CGPoint(x: cardOrigin.x - Self.shadowBleed, y: cardOrigin.y - Self.shadowBleed)
        let panelRect = CGRect(origin: panelOrigin, size: panelSize)

        if abs(controller.view.frame.width - panelSize.width) > 0.5 || abs(controller.view.frame.height - panelSize.height) > 0.5 {
            controller.view.frame = NSRect(origin: .zero, size: panelSize)
        }

        let isNewPresentation = activeToken != token || !panel.isVisible
        activeToken = token
        if Self.framesDiffer(panel.frame, panelRect) {
            panel.setFrame(panelRect, display: true)
        }

        // Tooltips appear at once: no open delay, no fade-in (enforced by scripts/check_repo_invariants.py).
        if isNewPresentation {
            panel.alphaValue = 1
            IndicatorOverlayWindowSupport.presentFloatingPanel(
                panel,
                level: NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 2)
            )
        } else if panel.alphaValue != 1 {
            panel.alphaValue = 1
        }
    }

    /// The card on screen for `token` (without its shadow margin), or nil.
    func visibleCardFrame(token: UUID) -> CGRect? {
        guard activeToken == token, let panel, panel.isVisible else { return nil }
        return panel.frame.insetBy(dx: Self.shadowBleed, dy: Self.shadowBleed)
    }

    func hide(token: UUID) {
        guard activeToken == token else { return }
        activeToken = nil
        guard let panel, panel.isVisible else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.10
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak panel] in
            Task { @MainActor [weak self, weak panel] in
                guard let self, self.activeToken == nil else { return }
                panel?.orderOut(nil)
            }
        })
    }

    func hideAll() {
        guard activeToken != nil || panel?.isVisible == true else { return }
        activeToken = nil
        panel?.orderOut(nil)
    }

    private func ensurePanel() -> FloatingTooltipPanel {
        if let panel {
            return panel
        }
        let panel = FloatingTooltipPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        IndicatorOverlayWindowSupport.configureFloatingPanel(
            panel,
            level: NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 2)
        )
        panel.ignoresMouseEvents = true
        panel.sharingType = .none
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.tabbingMode = .disallowed
        self.panel = panel
        return panel
    }

    private static func framesDiffer(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) > 0.5
            || abs(lhs.minY - rhs.minY) > 0.5
            || abs(lhs.width - rhs.width) > 0.5
            || abs(lhs.height - rhs.height) > 0.5
    }
}

/// Under the live text while dictating: how the hotkey is held (so a held
/// key and a double-tap lock never look alike) and which mic is recording.
/// The key's name is drawn as a keycap so it reads at a glance.
struct RecordingMetaLine: View {
    let hold: String
    var hotkey: String? = nil
    var micInfo: RecordingMicrophoneInfo? = nil
    var isAudioSilent: Bool = false
    var tooltipEdge: FloatingTooltipEdge = .below
    var micDisplay: MicChipDisplay = .name
    var micHasProblem: Bool = false
    var expandsWidth: Bool = true

    var body: some View {
        HStack(spacing: 6) {
            // The orb's lock badge already marks hands-free; the words say it here.
            holdText
                .lineLimit(1)
                .layoutPriority(1)
            if expandsWidth {
                Spacer(minLength: 12)
            }
            if let micInfo {
                RecordingMicChip(
                    info: micInfo,
                    isAudioSilent: isAudioSilent,
                    tooltipEdge: tooltipEdge,
                    display: micDisplay,
                    hasProblem: micHasProblem
                )
            }
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.white.opacity(0.72))
        .frame(maxWidth: expandsWidth ? .infinity : nil, minHeight: 16, alignment: .leading)
    }

    @ViewBuilder
    private var holdText: some View {
        let segments = RecordingKeycapTokenizer.tokenize(hold, hotkey: hotkey)
        if !segments.isEmpty {
            HStack(spacing: 4) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    switch segment {
                    case .text(let value):
                        Text(value)
                    case .keycap(let glyph):
                        Text(glyph)
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, glyph.count == 1 ? 4 : 5)
                            .frame(minWidth: 16, minHeight: 15)
                            .background(
                                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                    .fill(Color.white.opacity(0.12))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                            )
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(RecordingKeycapTokenizer.spokenLabel(for: hold))
        }
    }
}

/// Exposes the notch error card's fix/retry button as a VoiceOver custom action
/// on the collapsed strip element.
private struct NotchIssueActionAccessibility: ViewModifier {
    let issue: NotchIssuePresentation?
    let perform: (NotchIssuePresentation) -> Void

    func body(content: Content) -> some View {
        if let issue, let actionLabel = issue.actionLabel {
            content.accessibilityAction(named: Text(actionLabel)) {
                perform(issue)
            }
        } else {
            content
        }
    }
}

private struct OriginalRecordingLockPill: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "lock.fill")
                .font(.system(size: 8, weight: .bold))
            Text("Locked")
                .font(.system(size: 9, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule(style: .continuous)
                .fill(Color.white.opacity(0.1))
        )
    }
}

struct OriginalRecordingLockBadge: View {
    var size: CGFloat = 11

    var body: some View {
        Image(systemName: "lock.fill")
            .font(.system(size: max(5.5, size * 0.55), weight: .bold))
            .foregroundStyle(.black.opacity(0.85))
            .frame(width: size, height: size)
            .background(
                Circle()
                    .fill(Color.white.opacity(0.95))
            )
    }
}

// MARK: - Spectrum style selector
// Change this to preview different styles: .dotGrid, .pixelMatrix, .blob
private let activeSpectrumStyle: SpectrumStyle = .dotGrid

private enum SpectrumStyle {
    case dotGrid
    case pixelMatrix
    case blob
}

struct OriginalCompactSpectrumView: View {
    let mode: String
    let reactiveLevel: CGFloat?
    let isProcessing: Bool
    let progress: Double
    var customHue: Double? = nil

    var body: some View {
        Group {
            switch activeSpectrumStyle {
            case .dotGrid:
                DotGridSpectrumView(reactiveLevel: reactiveLevel, isProcessing: isProcessing, progress: progress)
            case .pixelMatrix:
                PixelMatrixSpectrumView(reactiveLevel: reactiveLevel, isProcessing: isProcessing, progress: progress)
            case .blob:
                BlobSpectrumView(reactiveLevel: reactiveLevel, isProcessing: isProcessing, progress: progress)
            }
        }
        .background {
            // Inner light, matching the orb's bloom: soft radial tint keyed
            // to the live audio level, bleeding past the spectrum bounds.
            GeometryReader { geometry in
                let size = min(geometry.size.width, geometry.size.height)
                Circle()
                    .fill(
                        RadialGradient(
                            stops: [
                                .init(color: glowTint.opacity(0.45), location: 0),
                                .init(color: glowTint.opacity(0.14), location: 0.5),
                                .init(color: .clear, location: 1),
                            ],
                            center: .center,
                            startRadius: 0,
                            endRadius: size * 0.5
                        )
                    )
                    .frame(width: size, height: size)
                    .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                    .scaleEffect(2.0)
            }
            .opacity(Double(flare) * 0.45)
            .allowsHitTesting(false)
        }
    }

    private var flare: CGFloat {
        let level = max(0, min(1, reactiveLevel ?? 0))
        let multiplier = originalModeTheme(for: mode)?.reactiveMultiplier ?? 1
        return min(1, pow(level, 0.55) * 1.15 * multiplier)
    }

    private var glowTint: Color {
        let isCustomizableMode = (mode == "listening" || mode == "processing")
        let hue = (isCustomizableMode ? customHue : nil) ?? originalModeTheme(for: mode)?.hue ?? 0.57
        return Color(hue: hue, saturation: 0.5, brightness: 0.95)
    }
}

// MARK: - 1. Dot Grid (3×3, center-out bloom)

/// Maps a raw normalized audio level into spectrum display energy.
/// Keeps dead silence (`<= 0.005`) at `0` so the visualizer stays visibly quiet
/// instead of lighting all rings when the microphone is delivering silence.
func spectrumDisplayLevel(
    reactiveLevel: CGFloat?,
    isProcessing: Bool,
    progress: Double,
    exponent: CGFloat = 0.4
) -> CGFloat {
    if isProcessing {
        let rawLevel = max(reactiveLevel ?? 0, 0.06)
        let progressBoost = CGFloat(max(0, min(1, progress))) * 0.08
        return min(1.0, pow(rawLevel, exponent) + progressBoost)
    }
    let clamped = max(0, min(1, reactiveLevel ?? 0))
    guard clamped > 0.005 else { return 0 }
    return min(1.0, pow(clamped, exponent))
}

private struct DotGridSpectrumView: View {
    let reactiveLevel: CGFloat?
    let isProcessing: Bool
    let progress: Double

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let gridSize = 3

    /// Unique phase offset per dot — seeded so the pattern is deterministic
    /// but feels organic. Each dot gets its own animation personality.
    private static let dotPhases: [Double] = {
        // Golden-ratio–spaced phases give a non-repeating but structured feel
        let phi = 1.6180339887
        return (0..<9).map { i in Double(i) * phi }
    }()

    /// Activation order: center first, then cardinal edges, then corners.
    /// Maps grid index → ring (0 = first to light, 2 = last).
    private static let activationRing: [Int] = [
        2, 1, 2,   // top row:    corner, edge, corner
        1, 0, 1,   // mid row:    edge, CENTER, edge
        2, 1, 2,   // bottom row: corner, edge, corner
    ]

    var body: some View {
        GeometryReader { geometry in
            let diameter = min(geometry.size.width, geometry.size.height)
            let isSilentIdle = !isProcessing && (reactiveLevel ?? 0) <= 0.005
            let interval = SystemLoadMonitor.shared.level.animationInterval(1.0 / 15.0)

            TimelineView(.animation(minimumInterval: interval, paused: reduceMotion || isSilentIdle)) { timeline in
                let time = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
                let level = spectrumDisplayLevel(
                    reactiveLevel: reactiveLevel,
                    isProcessing: isProcessing,
                    progress: progress,
                    exponent: 0.4
                )

                let spacing = diameter / CGFloat(gridSize + 1)
                let maxDotSize = spacing * 0.72

                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.07))

                    ForEach(0..<gridSize * gridSize, id: \.self) { index in
                        let row = index / gridSize
                        let col = index % gridSize
                        let style = Self.dotStyle(
                            index: index,
                            row: row,
                            col: col,
                            time: time,
                            level: level,
                            isProcessing: isProcessing
                        )
                        let dotSize = max(1.5, min(maxDotSize, maxDotSize * style.scale))
                        let x = spacing * (CGFloat(col) + 1)
                        let y = spacing * (CGFloat(row) + 1)

                        Circle()
                            .fill(Color.white.opacity(style.opacity))
                            .shadow(color: .white.opacity(style.intensity * 0.35), radius: dotSize * 0.4)
                            .frame(width: dotSize, height: dotSize)
                            .position(x: x, y: y)
                    }
                }
                .frame(width: diameter, height: diameter)
                .clipShape(Circle())
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }

    private struct DotStyle {
        let intensity: Double
        let opacity: Double
        let scale: CGFloat
    }

    private static func dotStyle(
        index: Int,
        row: Int,
        col: Int,
        time: Double,
        level: CGFloat,
        isProcessing: Bool
    ) -> DotStyle {
        let phase = dotPhases[index]
        let ring = activationRing[index]
        let sizeWobble = sin(time * 1.4 + phase * 2.0) * 0.04

        if isProcessing {
            // Rotating chase: outer 8 dots light up sequentially around the
            // perimeter; center pulses steadily so the user sees motion while
            // transcription/post-processing is running.
            if ring == 0 {
                let pulse = 0.55 + sin(time * 3.2) * 0.2
                return DotStyle(
                    intensity: pulse,
                    opacity: 0.35 + pulse * 0.55,
                    scale: 0.5 + CGFloat(pulse) * 0.3 + CGFloat(sizeWobble)
                )
            }
            let dx = Double(col) - 1
            let dy = Double(row) - 1
            let dotAngle = atan2(dy, dx)
            let revPerSec = 0.7
            let sweep = time * revPerSec * 2.0 * .pi
            var delta = (sweep - dotAngle).truncatingRemainder(dividingBy: 2.0 * .pi)
            if delta < 0 { delta += 2.0 * .pi }
            let tail = exp(-delta * 1.6)
            return DotStyle(
                intensity: tail,
                opacity: 0.16 + tail * 0.78,
                scale: 0.42 + CGFloat(tail) * 0.5 + CGFloat(sizeWobble)
            )
        }

        // Each ring activates at a staggered volume threshold:
        // ring 0 (center): 0.0 — always responds
        // ring 1 (edges):  0.1
        // ring 2 (corners): 0.2
        let ringThreshold = CGFloat(ring) * 0.1
        let dotEnergy = max(0, (level - ringThreshold) / max(0.01, 1.0 - ringThreshold))
        let freq = 1.8 + Double(ring) * 0.6
        let wave = sin(time * freq + phase)
        let wobble = wave * 0.12 * Double(dotEnergy)
        let intensity = max(0, min(1, Double(dotEnergy) + wobble))

        let idlePulse: Double
        if ring == 0 {
            idlePulse = 0.20 + sin(time * 1.2) * 0.06
        } else if ring == 1 {
            idlePulse = 0.14 + sin(time * 0.9 + phase) * 0.04
        } else {
            idlePulse = 0.08 + sin(time * 0.7 + phase) * 0.03
        }

        let opacity = intensity > 0.05 ? 0.3 + intensity * 0.6 : idlePulse
        let scale: CGFloat = intensity > 0.05
            ? 0.4 + CGFloat(intensity) * 0.6 + CGFloat(sizeWobble)
            : 0.32 + CGFloat(sizeWobble)

        return DotStyle(intensity: intensity, opacity: opacity, scale: scale)
    }
}

// MARK: - 4. Pixel Matrix (4×4 level meter, bottom-up fill)

private struct PixelMatrixSpectrumView: View {
    let reactiveLevel: CGFloat?
    let isProcessing: Bool
    let progress: Double

    private let cols = 4
    private let rows = 4

    var body: some View {
        GeometryReader { geometry in
            let diameter = min(geometry.size.width, geometry.size.height)

            TimelineView(.animation(minimumInterval: SystemLoadMonitor.shared.level.animationInterval(1.0 / 15.0))) { timeline in
                let time = timeline.date.timeIntervalSinceReferenceDate
                let level = spectrumDisplayLevel(
                    reactiveLevel: reactiveLevel,
                    isProcessing: isProcessing,
                    progress: progress,
                    exponent: 0.4
                )

                let inset: CGFloat = diameter * 0.18
                let available = diameter - inset * 2
                let cellSize = available / CGFloat(max(cols, rows))
                let gap: CGFloat = 1.0
                let pixelSize = cellSize - gap

                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.07))

                    ForEach(0..<rows * cols, id: \.self) { index in
                        let row = index / cols      // 0 = top
                        let col = index % cols
                        let invertedRow = rows - 1 - row  // 0 = bottom

                        let rowThreshold = CGFloat(invertedRow) / CGFloat(rows)

                        // Per-column ripple for variation
                        let colPhase = Double(col) * 1.3
                        let ripple = sin(time * 2.5 + colPhase) * 0.06 * Double(level)
                        let adjustedLevel = level + CGFloat(ripple)
                        let litAdjusted = adjustedLevel > rowThreshold

                        // Subtle idle glow on bottom row
                        let idleGlow = invertedRow == 0 ? 0.15 + sin(time * 1.2 + Double(col) * 0.8) * 0.05 : 0.0

                        let opacity = litAdjusted ? (0.4 + Double(1.0 - rowThreshold) * 0.5) : idleGlow

                        let x = inset + cellSize * CGFloat(col) + cellSize / 2
                        let y = inset + cellSize * CGFloat(row) + cellSize / 2

                        RoundedRectangle(cornerRadius: 1, style: .continuous)
                            .fill(Color.white.opacity(opacity))
                            .frame(width: pixelSize, height: pixelSize)
                            .position(x: x, y: y)
                    }
                }
                .frame(width: diameter, height: diameter)
                .clipShape(Circle())
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

// MARK: - 5. Morphing Blob

private struct BlobSpectrumView: View {
    let reactiveLevel: CGFloat?
    let isProcessing: Bool
    let progress: Double

    var body: some View {
        GeometryReader { geometry in
            let diameter = min(geometry.size.width, geometry.size.height)

            TimelineView(.animation(minimumInterval: SystemLoadMonitor.shared.level.animationInterval(1.0 / 15.0))) { timeline in
                let time = timeline.date.timeIntervalSinceReferenceDate
                let level = spectrumDisplayLevel(
                    reactiveLevel: reactiveLevel,
                    isProcessing: isProcessing,
                    progress: progress,
                    exponent: 0.45
                )

                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.07))

                    BlobShape(time: time, level: Double(level))
                        .fill(Color.white.opacity(0.75))
                        .frame(
                            width: diameter * (0.35 + level * 0.5),
                            height: diameter * (0.35 + level * 0.5)
                        )
                }
                .frame(width: diameter, height: diameter)
                .clipShape(Circle())
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

private struct BlobShape: Shape {
    var time: Double
    var level: Double

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(time, level) }
        set { time = newValue.first; level = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let baseRadius = min(rect.width, rect.height) / 2
        let pointCount = 64

        var path = Path()

        for i in 0..<pointCount {
            let angle = (Double(i) / Double(pointCount)) * .pi * 2

            // Multiple sine waves create organic deformation
            let deform1 = sin(angle * 3 + time * 1.8) * 0.12 * level
            let deform2 = sin(angle * 5 - time * 2.3) * 0.08 * level
            let deform3 = sin(angle * 2 + time * 1.1) * 0.06
            let breath = sin(time * 1.4) * 0.03

            let r = baseRadius * (1.0 + deform1 + deform2 + deform3 + breath)

            let point = CGPoint(
                x: center.x + CGFloat(cos(angle) * r),
                y: center.y + CGFloat(sin(angle) * r)
            )

            if i == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }

        path.closeSubpath()
        return path
    }
}

struct OriginalCompactSuccessStrip: View {
    let mode: String
    let message: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: originalModeTheme(for: mode)?.iconName ?? "doc.on.doc.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(originalModeAccentColor(for: mode))

            Text(message)
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .lineLimit(1)
                .foregroundStyle(.white.opacity(0.86))
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
}

@MainActor
final class NotchAppMetadataCache {
    struct Providers {
        var applicationURL: (String) -> URL?
        var iconForPath: (String) -> NSImage?
        var displayNameForURL: (URL) -> String?

        static let live = Providers(
            applicationURL: { bundleId in
                NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId)
            },
            iconForPath: { path in
                NSWorkspace.shared.icon(forFile: path)
            },
            displayNameForURL: { appURL in
                let bundle = Bundle(url: appURL)
                return bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                    ?? bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
                    ?? appURL.deletingPathExtension().lastPathComponent
            }
        )
    }

    private struct Entry {
        var appURL: URL?
        var resolvedAt: ContinuousClock.Instant
        var icon: NSImage?
        var hasResolvedIcon = false
        var displayName: String?
        var hasResolvedDisplayName = false
    }

    static let shared = NotchAppMetadataCache()

    private let capacity: Int
    private let positiveTTL: Duration
    private let negativeTTL: Duration
    private let providers: Providers
    private let now: () -> ContinuousClock.Instant
    private var entries: [String: Entry] = [:]
    private var lruOrder: [String] = []

    init(
        capacity: Int = 64,
        positiveTTL: Duration = .seconds(300),
        negativeTTL: Duration = .seconds(30),
        providers: Providers = .live,
        now: @escaping () -> ContinuousClock.Instant = { .now }
    ) {
        self.capacity = max(1, capacity)
        self.positiveTTL = positiveTTL
        self.negativeTTL = negativeTTL
        self.providers = providers
        self.now = now
    }

    func clear() {
        entries.removeAll()
        lruOrder.removeAll()
    }

    func icon(forBundleId bundleId: String) -> NSImage? {
        guard let url = resolveApplicationURL(forBundleId: bundleId),
              var entry = entries[bundleId]
        else { return nil }
        if entry.hasResolvedIcon {
            touch(bundleId)
            return entry.icon
        }
        let image = providers.iconForPath(url.path)
        entry.icon = image
        entry.hasResolvedIcon = true
        entries[bundleId] = entry
        touch(bundleId)
        return image
    }

    func displayName(forBundleId bundleId: String) -> String? {
        guard let url = resolveApplicationURL(forBundleId: bundleId),
              var entry = entries[bundleId]
        else { return nil }
        if entry.hasResolvedDisplayName {
            touch(bundleId)
            return entry.displayName
        }
        let name = providers.displayNameForURL(url)
        entry.displayName = name
        entry.hasResolvedDisplayName = true
        entries[bundleId] = entry
        touch(bundleId)
        return name
    }

    private func resolveApplicationURL(forBundleId bundleId: String) -> URL? {
        let currentTime = now()
        if let existing = entries[bundleId] {
            let ttl = existing.appURL == nil ? negativeTTL : positiveTTL
            if existing.resolvedAt.duration(to: currentTime) < ttl {
                touch(bundleId)
                return existing.appURL
            }
        }
        let url = providers.applicationURL(bundleId)
        let entry = Entry(appURL: url, resolvedAt: currentTime)
        store(entry, forKey: bundleId)
        return url
    }

    private func store(_ entry: Entry, forKey key: String) {
        entries[key] = entry
        touch(key)
        while lruOrder.count > capacity {
            let evicted = lruOrder.removeFirst()
            entries.removeValue(forKey: evicted)
        }
    }

    private func touch(_ key: String) {
        lruOrder.removeAll { $0 == key }
        lruOrder.append(key)
    }
}

struct OriginalContextIconBadge: View {
    let bundleId: String?
    let browserURL: String?

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.black.opacity(0.75))
                .frame(width: 26, height: 26)

            if let faviconURL = BrowserWebsiteDisplay.faviconURL(from: browserURL) {
                AsyncImage(url: faviconURL) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 20, height: 20)
                            .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                    default:
                        fallbackIcon
                    }
                }
            } else {
                fallbackIcon
            }
        }
    }

    @ViewBuilder
    private var fallbackIcon: some View {
        if let image = nsImage {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 20, height: 20)
                .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
        }
    }

    private var nsImage: NSImage? {
        guard let bundleId else { return nil }
        if bundleId == Bundle.main.bundleIdentifier {
            return NSApp.applicationIconImage
        }
        return NotchAppMetadataCache.shared.icon(forBundleId: bundleId)
    }
}

@MainActor
func originalContextLabel(bundleId: String?, windowTitle: String?, browserURL: String?) -> String {
    if let website = BrowserWebsiteDisplay.from(
        windowTitle: windowTitle,
        browserURL: browserURL,
        bundleId: bundleId
    ) {
        return website.title
    }

    if let title = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
       !title.isEmpty {
        return title
    }

    guard let bundleId,
          let displayName = NotchAppMetadataCache.shared.displayName(forBundleId: bundleId)
    else {
        return "Resonant"
    }

    return displayName
}

struct OriginalNotchHeader: View {
    @Environment(AppState.self) private var appState

    let coordinator: NotchCoordinator

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 0) {
                OriginalHeaderTabButton(
                    icon: "house.fill",
                    isSelected: coordinator.currentTab == .home
                ) {
                    coordinator.currentTab = .home
                }

                OriginalHeaderTabButton(
                    icon: "pin.fill",
                    isSelected: coordinator.currentTab == .screens
                ) {
                    coordinator.currentTab = .screens
                }
            }
            .padding(3)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.08))
            )

            Spacer(minLength: 0)

            if appState.pendingDeliveryRecoveryID != nil {
                Menu {
                    Button("Copy again") { appState.copyPendingDictation() }
                    Button("Open transcript") { appState.openPendingDictation() }
                    Button("Dismiss reminder") { appState.dismissPendingDictationRecovery() }
                } label: {
                    Label("Dictation saved", systemImage: "doc.on.clipboard")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.orange)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            OriginalHomeHeaderButton(icon: "gearshape.fill") {
                appState.showPrimaryWindow(selectedTab: .appearance)
            }
        }
    }
}

struct OriginalIdleHomeView: View {
    @Environment(AppState.self) private var appState
    let coordinator: NotchCoordinator

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack(alignment: .bottomTrailing) {
                OriginalOrbView(
                    mode: coordinator.voiceMode,
                    reactiveLevel: 0.12,
                    expression: nil,
                    customHue: appState.settingsManager.dictationOrbHue
                )
                .frame(width: 58, height: 58)

                if coordinator.targetBundleId != nil || coordinator.targetBrowserURL != nil {
                    OriginalContextIconBadge(
                        bundleId: coordinator.targetBundleId,
                        browserURL: coordinator.targetBrowserURL
                    )
                        .offset(x: 8, y: 8)
                } else {
                    Image(systemName: "waveform")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.black.opacity(0.72)))
                        .offset(x: 8, y: 8)
                }
            }
            .padding(.all, 5)
            .padding(.leading, 8)

            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusTitle)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    Text(statusSubtitle)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(.gray)
                        .lineLimit(1)

                    Text(detailLabel)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.38))
                        .lineLimit(1)
                        .padding(.top, 3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 8) {
                    OriginalGhostActionButton(
                        systemImage: appState.settingsManager.soundsEnabled ? "speaker.wave.2" : "speaker.slash",
                        tooltip: appState.settingsManager.soundsEnabled ? "Sounds on" : "Sounds off"
                    ) {
                        appState.settingsManager.soundsEnabled.toggle()
                    }

                    OriginalGhostActionButton(
                        systemImage: "doc.on.doc",
                        isEnabled: appState.canReuseLastDictation,
                        tooltip: "Copy last dictation"
                    ) {
                        appState.copyLastDictation()
                    }

                    OriginalGhostActionButton(
                        systemImage: "arrow.counterclockwise",
                        isEnabled: appState.canReuseLastDictation,
                        tooltip: "Retry last dictation"
                    ) {
                        Task { await appState.retryLastDictation() }
                    }

                    if let manager = appState.meetingRecorderManager {
                        OriginalGhostActionButton(
                            systemImage: manager.isRecording ? "stop.circle.fill" : "video.fill",
                            isEnabled: true,
                            tooltip: manager.isRecording ? "Stop meeting" : "Record meeting"
                        ) {
                            Task {
                                if manager.isRecording {
                                    await appState.stopMeetingRecording()
                                } else {
                                    await appState.startMeetingRecording(startOrigin: .notch)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var statusTitle: String {
        if coordinator.isMeetingRecording {
            return "Recording Meeting"
        }
        if case .done(let text) = coordinator.state {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Copied" : compactLabel(trimmed, maxLength: 22)
        }
        return "Ready"
    }

    private var statusSubtitle: String {
        if coordinator.isMeetingRecording {
            if let app = coordinator.meetingDetectedApp {
                return app
            }
            return "Tap stop to end"
        }
        if case .done = coordinator.state {
            return "Copied"
        }
        if let routingMessage = appState.inputRoutingMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
           !routingMessage.isEmpty {
            return compactLabel(routingMessage, maxLength: 34)
        }
        return "Hold \(shortHotkeyLabel) to dictate"
    }

    private var detailLabel: String {
        if let routingMessage = appState.inputRoutingMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
           !routingMessage.isEmpty {
            return compactLabel(routingMessage, maxLength: 24)
        }
        return "\(shortHotkeyLabel) + Space • \(shortMicrophoneLabel)"
    }

    private var shortHotkeyLabel: String {
        appState.settingsManager.hotkeyTrigger.shortName
    }

    private var shortMicrophoneLabel: String {
        compactLabel(appState.activeInputDeviceName ?? "System Default", maxLength: 12)
    }

    private func compactLabel(_ text: String, maxLength: Int = 18) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength else { return trimmed }
        return String(trimmed.prefix(maxLength - 1)) + "…"
    }
}

private struct OriginalHomeHeaderButton: View {
    let icon: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Capsule(style: .continuous)
                .fill(Color.white.opacity(isHovered ? 0.14 : 0.08))
                .frame(width: 30, height: 28)
                .overlay {
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(isHovered ? 1.0 : 0.88))
                }
                .contentShape(Capsule(style: .continuous))
                .scaleEffect(isHovered ? 1.06 : 1.0)
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .onHover { hovering in
            withAnimation(.spring(response: 0.22, dampingFraction: 0.84)) {
                isHovered = hovering
            }
        }
    }
}

private struct OriginalHeaderTabButton: View {
    let icon: String
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isSelected ? .white.opacity(0.92) : isHovered ? .white.opacity(0.7) : .gray)
                .frame(width: 36, height: 28)
                .background(
                    Capsule(style: .continuous)
                        .fill(isSelected ? Color.white.opacity(0.12) : isHovered ? Color.white.opacity(0.06) : .clear)
                )
                .scaleEffect(isHovered && !isSelected ? 1.06 : 1.0)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .onHover { hovering in
            withAnimation(.spring(response: 0.22, dampingFraction: 0.84)) {
                isHovered = hovering
            }
        }
    }
}

private struct OriginalGhostActionButton: View {
    let systemImage: String
    var isEnabled = true
    let tooltip: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isHovered ? Color.white : Color.white.opacity(0.35))
                .frame(width: 28, height: 28)
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.white.opacity(isHovered ? 0.08 : 0))
                )
                .scaleEffect(isHovered ? 1.08 : 1.0)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.15)
        .clickableCursor()
        .help(tooltip)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
    }
}

// MARK: - Hot Mic Views



struct HotMicPanelContent: View {
    let reactiveLevel: CGFloat
    var liveMeter: NotchLiveMeterModel? = nil
    let liveText: String
    let hotWord: String

    var body: some View {
        HStack(spacing: 18) {
            ZStack(alignment: .bottomTrailing) {
                LiveOriginalOrbView(
                    mode: "hotMic",
                    liveMeter: liveMeter,
                    fallbackLevel: reactiveLevel,
                    expression: nil
                )
                .frame(width: 58, height: 58)

                HotMicRecordingDot(size: 14)
                    .offset(x: 4, y: 4)
            }
            .padding(.all, 6)
            .padding(.leading, 10)

            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 4) {
                    Text("Hot Mic")
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(.white.opacity(0.38))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    HotMicWordPill(word: hotWord)
                }

                Spacer(minLength: 10)

                if liveText.isEmpty {
                    LiveOriginalWaveformView(
                        liveMeter: liveMeter,
                        fallbackLevel: reactiveLevel,
                        accentColor: NSColor(originalModeAccentColor(for: "hotMic"))
                    )
                    .frame(height: 44)
                } else {
                    Text(liveText)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: 44)
                }

                Spacer(minLength: 10)

                Text("Listening...")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }
}

private struct HotMicRecordingDot: View {
    var size: CGFloat = 11

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.red.opacity(0.45))
                .frame(width: size * 1.45, height: size * 1.45)
                .blur(radius: 3)
                .opacity(isPulsing ? 0.85 : 0.4)
            Circle()
                .fill(Color.red)
                .frame(width: size, height: size)
        }
        .scaleEffect(isPulsing ? 1.12 : 1.0)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.spring(duration: 1.0, bounce: 0.3).repeatForever(autoreverses: true)) {
                isPulsing = true
            }
        }
    }
}

private struct HotMicWordPill: View {
    let word: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "waveform")
                .font(.system(size: 8, weight: .bold))
            Text("\"\(word)\"")
                .font(.system(size: 9, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule(style: .continuous)
                .fill(Color.red.opacity(0.25))
        )
    }
}

extension AppState {
    /// The fix behind a dictation error's action button, shared by the notch
    /// card and the menu bar's "last problem" item.
    func performNotchIssueFix(message errorMessage: String, subtype errorSubtype: NotchOverlayState.ErrorSubtype?) {
        let msg = errorMessage.lowercased()

        // Exact microphone guidance first: a device name inside the message
        // must not be matched by the keyword checks below.
        if errorSubtype == .microphone,
           DictationMicrophoneGuidance.opensMicrophonePicker(errorMessage) {
            let inMeetingContext = meetingRecorderManager?.isRecording == true
                || meetingCompanionState.phase == .error
            showPrimaryWindow(selectedTab: inMeetingContext ? .meetingSettings : .dictation)
            return
        }

        // System Settings deep links
        if errorSubtype == .meetingSystemAudio
            || msg.contains("screen & system audio")
            || msg.contains("system audio recording") {
            let candidates = [
                "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture",
                "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
            ]
            if let url = candidates.compactMap(URL.init(string:)).first(where: { NSWorkspace.shared.open($0) }) {
                _ = url
            } else {
                showPrimaryWindow(selectedTab: .meetingSettings)
            }
        } else if msg.contains("input monitoring") {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
        } else if msg.contains("accessibility") {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        } else if msg.contains("permission")
                    || msg.contains("privacy")
                    || msg.contains("enable microphone")
                    || msg.contains("microphone access") {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
        } else if errorSubtype == .microphone || msg.contains("microphone") {
            let inMeetingContext = meetingRecorderManager?.isRecording == true
                || meetingCompanionState.phase == .error
            showPrimaryWindow(selectedTab: inMeetingContext ? .meetingSettings : .dictation)
        } else if errorSubtype == .transcription && msg.contains("no speech") {
            // "No speech detected from X" → open Resonant mic settings
            showPrimaryWindow(selectedTab: .dictation)
        } else if errorSubtype == .model {
            showPrimaryWindow(selectedTab: .models)
        } else if msg.contains("ai & processing") || msg.contains("settings › ai") || msg.contains("local ai") {
            showAISettings()
        } else if msg.contains("model") || msg.contains("transform") || msg.contains("empty text")
                    || msg.contains("focus") || msg.contains("click") || errorSubtype == .paste {
            // Non-actionable errors: dismiss (coordinator auto-clears on timeout)
        } else {
            showPrimaryWindow(selectedTab: .dictation)
        }
    }
}
