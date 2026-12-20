import SwiftUI

/// Resonant embedded notch view, ported closer to the original boring-notch layout.
struct NotchContentView: View {
    @Environment(AppState.self) private var appState

    var coordinator: NotchCoordinator

    @State private var clipWidth: CGFloat = NotchSizes.fallbackClosedWidth
    @State private var clipHeight: CGFloat = NotchSizes.fallbackClosedHeight

    var body: some View {
        let overlayMode = appState.settingsManager.overlayMode
        let presentationStyle = coordinator.presentationStyle(for: overlayMode)
        let targetSize = coordinator.preferredSize(for: overlayMode)

        ZStack(alignment: .top) {
            backgroundLayer(for: presentationStyle)

            Group {
                switch presentationStyle {
                case .compact:
                    compactContent
                        .frame(maxHeight: .infinity)
                        .transition(.notchContentSwap)
                case .minimal:
                    minimalContent
                        .transition(.notchContentSwap)
                case .panel:
                    panelContent
                        .transition(.notchContentSwap)
                }
            }
            .padding(.horizontal, horizontalPadding(for: presentationStyle))
            .environment(coordinator.noiseWarning)

            if coordinator.expressionVisible,
               let expression = coordinator.activeExpression,
               coordinator.isOpen(for: overlayMode) {
                ExpressionView(expression: expression)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    .zIndex(1)
            }
        }
        .frame(width: clipWidth, height: clipHeight, alignment: .top)
        .clipShape(
            NotchShape(
                topCornerRadius: NotchSizes.closedTopCornerRadius,
                bottomCornerRadius: bottomCornerRadius(for: presentationStyle)
            )
        )
        .background(alignment: .top) {
            // Pre-fill the target area with black so the desktop never
            // flashes through during expansion (panel resize is async).
            NotchShape(
                topCornerRadius: NotchSizes.closedTopCornerRadius,
                bottomCornerRadius: bottomCornerRadius(for: presentationStyle)
            )
            .fill(Color.black)
            .frame(width: targetSize.width, height: targetSize.height)
        }
        .overlay {
            // Edge light: hairline catching the bottom rim of the glass.
            // Top stays unstroked so the shape remains seamless with the
            // bezel; hidden in compact so the hardware notch reads as pure
            // hardware.
            NotchShape(
                topCornerRadius: NotchSizes.closedTopCornerRadius,
                bottomCornerRadius: bottomCornerRadius(for: presentationStyle)
            )
            .stroke(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .clear, location: 0.5),
                        .init(color: .white.opacity(0.07), location: 0.8),
                        .init(color: .white.opacity(0.22), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.5
            )
            .opacity(presentationStyle == .compact ? 0 : 1)
            .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(NotchMotion.animation, value: coordinator.voiceMode)

        .animation(NotchMotion.animation, value: coordinator.showsHome)
        .animation(NotchMotion.animation, value: coordinator.activeLearningPrompt?.id)
        .animation(NotchMotion.animation, value: overlayMode)
        .animation(NotchMotion.animation, value: coordinator.activeModelTransfer != nil)
        .onChange(of: targetSize.width) { _, newWidth in
            withAnimation(newWidth > clipWidth ? NotchMotion.openWidthAnimation : closeAnimation) {
                clipWidth = newWidth
            }
        }
        .onChange(of: targetSize.height) { _, newHeight in
            withAnimation(newHeight > clipHeight ? NotchMotion.openHeightAnimation : closeAnimation) {
                clipHeight = newHeight
            }
        }
        .onAppear {
            let size = coordinator.preferredSize(for: appState.settingsManager.overlayMode)
            clipWidth = size.width
            clipHeight = size.height
        }
    }

    /// A session notch that just ended poofs away (NotchDismissPoof) rather
    /// than shrinking, so the real shape ducks out fast underneath the ghost.
    private var closeAnimation: Animation {
        if let poofedAt = coordinator.lastDismissPoofAt,
           ContinuousClock.now - poofedAt < .milliseconds(100) {
            return NotchMotion.poofCollapseAnimation
        }
        return NotchMotion.closeAnimation
    }

    @ViewBuilder
    private func backgroundLayer(for presentationStyle: NotchPresentationStyle) -> some View {
        NotchShape(
            topCornerRadius: NotchSizes.closedTopCornerRadius,
            bottomCornerRadius: bottomCornerRadius(for: presentationStyle)
        )
        .fill(Color.black)
    }

    @ViewBuilder
    private var compactContent: some View {
        switch coordinator.state {
        case .done(let text):
            OriginalCompactSuccessStrip(mode: coordinator.voiceMode, message: text)
                .padding(.horizontal, 10)
        default:
            Color.clear
        }
    }

    /// The meeting ears (`MeetingIndicatorStyle.notch`): a recording dot and
    /// the elapsed time left of the notch, the microphone (plus a speaker when
    /// the call's audio is captured too) right of it. They never drop below the
    /// menu bar, so a call's toolbar or shared screen stays clear. One click
    /// opens the notes panel with Stop, Pause and Bookmark.
    @ViewBuilder
    private var meetingMinimalStrip: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let manager = appState.meetingRecorderManager
            let elapsed = manager?.effectiveRecordingElapsed(now: context.date) ?? coordinator.meetingElapsed
            let isPaused = manager?.isPaused ?? false
            let micName = manager?.activeMicrophoneName
            let shortMic = MeetingIndicatorLabel.shortMicrophoneName(
                micName,
                maxLength: NotchSizes.meetingEarMicrophoneLength
            )
            let capturesSystemAudio = manager.map { $0.isRecording && $0.captureMode == .onlineCall } ?? false
            let closedNotchSize = currentClosedNotchSize()
            let earWidth = NotchSizes.meetingEarContentWidth(for: closedNotchSize)

            HStack(spacing: 0) {
                HStack(spacing: 6) {
                    MeetingRecordingDot(isPaused: isPaused)
                    Text(MeetingIndicatorLabel.elapsed(elapsed))
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(isPaused ? 0.5 : 0.86))
                        .lineLimit(1)
                        .fixedSize()
                }
                .frame(width: earWidth)

                Color.clear
                    .frame(width: closedNotchSize.width)

                HStack(spacing: 4) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 9, weight: .semibold))
                    if let shortMic {
                        Text(shortMic)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if capturesSystemAudio {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.system(size: 9, weight: .semibold))
                    }
                }
                .foregroundStyle(.white.opacity(0.62))
                .frame(width: earWidth)
            }
            .frame(height: closedNotchSize.height)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .contentShape(Rectangle())
            .onTapGesture {
                appState.showActiveMeetingCompanion()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(MeetingIndicatorLabel.accessibilityLabel(
                elapsed: elapsed,
                isPaused: isPaused,
                microphoneName: micName,
                capturesSystemAudio: capturesSystemAudio
            ))
            .accessibilityHint("Opens meeting notes and controls")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                appState.showActiveMeetingCompanion()
            }
        }
    }

    @ViewBuilder
    private var minimalContent: some View {
        if coordinator.showsMeetingStrip {
            meetingMinimalStrip
        } else if coordinator.showsLearningPromptInNotch,
                  let prompt = coordinator.activeLearningPrompt {
            WordLearningPromptCardView(
                prompt: prompt,
                countdown: coordinator.learningPromptCountdown,
                isHovered: coordinator.isLearningPromptHovered,
                style: .notchMinimal(closedNotchHeight: currentClosedNotchSize().height),
                onAction: { action in
                    coordinator.triggerLearningPromptAction(action, for: prompt.id)
                },
                onHoverChange: { hovered in
                    coordinator.setLearningPromptHovered(hovered)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else if case .idle = coordinator.state,
                  let transfer = coordinator.activeModelTransfer {
            NotchModelTransferContent(
                transfer: transfer,
                closedNotchHeight: currentClosedNotchSize().height
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            let isError = coordinator.voiceMode == "error"
            let isProcessingDisplay = coordinator.voiceMode == "processing" || coordinator.isCommandThinking
            let errorMessage: String? = if case .error(let msg, _) = coordinator.state { msg } else { nil }
            let notice: NotchOverlayState.Notice? = if case .notice(let notice) = coordinator.state { notice } else { nil }

            MinimalStrip(
                mode: coordinator.voiceMode,
                reactiveLevel: nil,
                liveMeter: isProcessingDisplay ? nil : coordinator.liveMeter,
                isProcessing: isProcessingDisplay,
                progress: coordinator.processingProgress,
                statusText: statusText,
                isLocked: coordinator.isRecordingLocked,
                isError: isError,
                errorMessage: errorMessage,
                errorSubtype: coordinator.errorSubtype,
                notice: notice,
                isHotMic: coordinator.isHotMicActive,
                hotMicLiveText: coordinator.hotMicLiveText,
                recordingLiveText: coordinator.effectiveNotchRecordingLiveText,
                recordingHint: coordinator.effectiveRecordingHint,
                recordingSelectionLabel: coordinator.recordingSelectionLabel,
                recordingHold: recordingHoldLabel,
                recordingHotkey: hotkeyName,
                recordingMicInfo: coordinator.recordingMicInfo,
                isAudioSilent: coordinator.isAudioInputSilent,
                closedNotchSize: currentClosedNotchSize()
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var panelContent: some View {
        if coordinator.expressionVisible {
            Color.clear
        } else if coordinator.showsHome {
            VStack(spacing: 12) {
                OriginalNotchHeader(coordinator: coordinator)
                Group {
                    switch coordinator.currentTab {
                    case .home:
                        OriginalIdleHomeView(coordinator: coordinator)
                    case .screens:
                        ScreenPickerView()
                    }
                }
                .animation(NotchMotion.animation, value: coordinator.currentTab)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, 8)
            .padding(.bottom, 12)
            .transition(.notchContentSwap)
        } else if coordinator.isHotMicActive {
            HotMicPanelContent(
                reactiveLevel: 0,
                liveMeter: coordinator.liveMeter,
                liveText: coordinator.hotMicLiveText ?? "",
                hotWord: appState.settingsManager.hotWord
            )
            .transition(.notchContentSwap)
        } else if case .notice(let notice) = coordinator.state {
            NoticePanelContent(notice: notice)
                .transition(.notchContentSwap)
        } else if coordinator.showsLearningPromptInNotch,
                  let prompt = coordinator.activeLearningPrompt {
            WordLearningPromptCardView(
                prompt: prompt,
                countdown: coordinator.learningPromptCountdown,
                isHovered: coordinator.isLearningPromptHovered,
                style: .notchPanel,
                onAction: { action in
                    coordinator.triggerLearningPromptAction(action, for: prompt.id)
                },
                onHoverChange: { hovered in
                    coordinator.setLearningPromptHovered(hovered)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .transition(.notchContentSwap)
        } else if case .idle = coordinator.state,
                  let transfer = coordinator.activeModelTransfer {
            NotchModelTransferContent(transfer: transfer, closedNotchHeight: nil)
                .transition(.notchContentSwap)
        } else {
            let isCommandProcessing = coordinator.voiceMode == "command" && coordinator.isCommandThinking
            let orbMode = coordinator.voiceMode
            HStack(spacing: 18) {
                ZStack(alignment: .bottomTrailing) {
                    LiveOriginalOrbView(
                        mode: orbMode,
                        liveMeter: coordinator.liveMeter,
                        fallbackLevel: 0,
                        expression: nil,
                        customHue: appState.settingsManager.dictationOrbHue,
                        isDimmed: coordinator.isAudioInputSilent && !isCommandProcessing && coordinator.voiceMode != "processing"
                    )
                    .frame(width: 58, height: 58)

                    if coordinator.targetBundleId != nil || coordinator.targetBrowserURL != nil {
                        OriginalContextIconBadge(
                            bundleId: coordinator.targetBundleId,
                            browserURL: coordinator.targetBrowserURL
                        )
                            .offset(x: 8, y: 8)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if originalModeTheme(for: coordinator.voiceMode) != nil {
                        OriginalModeIconBadge(mode: coordinator.voiceMode, size: 18, iconSize: 10)
                            .offset(x: -6, y: 6)
                    }
                }
                .padding(.all, 6)
                .padding(.leading, 10)

                OriginalTranscriptPanel(
                    title: originalContextLabel(
                        bundleId: coordinator.targetBundleId,
                        windowTitle: coordinator.targetWindowTitle,
                        browserURL: coordinator.targetBrowserURL
                    ),
                    statusText: statusText,
                    reactiveLevel: nil,
                    liveMeter: (coordinator.voiceMode == "processing" || coordinator.isCommandThinking) ? nil : coordinator.liveMeter,
                    isProcessing: coordinator.voiceMode == "processing" || coordinator.isCommandThinking,
                    progress: coordinator.processingProgress,
                    mode: orbMode,
                    isLocked: coordinator.isRecordingLocked,
                    micInfo: coordinator.isCommandThinking ? nil : coordinator.recordingMicInfo,
                    isAudioSilent: coordinator.isAudioInputSilent
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, 8)
            .padding(.bottom, 12)
            .transition(.notchContentSwap)
        }
    }

    private var hotkeyName: String {
        let trigger = appState.settingsManager.hotkeyTrigger
        return trigger == .fn ? "fn" : trigger.shortName
    }

    private var recordingHoldLabel: String? {
        switch coordinator.state {
        case .recording(let mode, _, _):
            return NotchCoordinator.recordingHoldLabel(
                mode: mode,
                locked: coordinator.isRecordingLocked,
                hotkey: hotkeyName,
                hotkeyMode: appState.settingsManager.hotkeyMode
            )
        case .command(.listening):
            return NotchCoordinator.recordingHoldLabel(
                mode: .command,
                locked: false,
                hotkey: hotkeyName,
                hotkeyMode: appState.settingsManager.hotkeyMode
            )
        default:
            return nil
        }
    }

    private var statusText: String {
        switch coordinator.state {
        case .recording(let mode, _, _):
            if let liveText = coordinator.effectiveNotchRecordingLiveText?.trimmingCharacters(in: .whitespacesAndNewlines),
               !liveText.isEmpty {
                return liveText
            }
            if let recordingHint = coordinator.effectiveRecordingHint {
                return recordingHint
            }
            if mode == .dictation, let selectionLabel = coordinator.recordingSelectionLabel {
                return selectionLabel
            }
            // How it's held and which mic, e.g. "Holding fn · AirPods Pro".
            if let hold = recordingHoldLabel {
                return [hold, coordinator.recordingMicInfo?.name].compactMap { $0 }.joined(separator: " · ")
            }
            if coordinator.isRecordingLocked {
                return mode == .memo ? "Memo locked. Keep talking..." : "Locked. Keep talking..."
            }
            return mode == .memo ? "Recording memo..." : "Listening..."
        case .processing(_, let stage):
            return stage
        case .done(let text):
            return text
        case .notice(let notice):
            return notice.detail ?? notice.title
        case .error(let message, _):
            return message
        case .idle:
            return "Ready"
        case .hotMic:
            return "Hot mic"
        case .command(let stage):
            switch stage {
            case .listening:
                return coordinator.commandListeningStatusText
            case .thinking(let status):
                return status
            case .result(let text, _):
                return text
            }
        }
    }

    private func horizontalPadding(for presentationStyle: NotchPresentationStyle) -> CGFloat {
        switch presentationStyle {
        case .compact:
            return 0
        case .minimal:
            return NotchSizes.minimalStripHorizontalPadding(for: currentClosedNotchSize())
        case .panel:
            return 28
        }
    }

    private func bottomCornerRadius(for presentationStyle: NotchPresentationStyle) -> CGFloat {
        switch presentationStyle {
        case .compact:
            return NotchSizes.closedBottomCornerRadius
        case .minimal:
            if case .error = coordinator.state {
                return NotchSizes.openBottomCornerRadius
            }
            if coordinator.showsLearningPromptInNotch {
                return NotchSizes.openBottomCornerRadius
            }
            if case .idle = coordinator.state, coordinator.activeModelTransfer != nil {
                return NotchSizes.openBottomCornerRadius
            }
            // Tighter radius so the NotchShape clipShape doesn't eat into
            // the orb/spectrum content at the bottom corners.
            return 8
        case .panel:
            return NotchSizes.openBottomCornerRadius
        }
    }
}

/// The meeting ears' recording dot: red while recording, a dim pause bar
/// while paused. Static on purpose; the ticking clock already shows it's live,
/// and a pulse beside the camera for an hour is hard to ignore.
private struct MeetingRecordingDot: View {
    let isPaused: Bool

    var body: some View {
        ZStack {
            if isPaused {
                GlassPillPauseGlyph(
                    barWidth: 1.5,
                    barHeight: 7.0,
                    gap: 2.0,
                    cornerRadius: 0.5,
                    color: .white.opacity(0.6)
                )
                .frame(width: 9, height: 9)
            } else {
                Circle()
                    .fill(Color(red: 1, green: 0.27, blue: 0.23))
                    .frame(width: 7, height: 7)
            }
        }
        .frame(width: 9, height: 9)
    }
}

private struct NoticePanelContent: View {
    let notice: NotchOverlayState.Notice

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: notice.icon)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.blue.opacity(0.9))
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 4) {
                Text(notice.title)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                if let detail = notice.detail {
                    Text(detail)
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }

            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }
}

private struct NotchModelTransferContent: View {
    let transfer: IndicatorModelTransferState
    let closedNotchHeight: CGFloat?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if transfer.isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                } else {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                }
                Text(transfer.statusText)
                    .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let progress = transfer.progress {
                    Text("\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.68))
                }
            }
            if let progress = transfer.progress {
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.16))
                    .frame(height: 3)
                    .overlay(alignment: .leading) {
                        GeometryReader { geo in
                            Capsule(style: .continuous)
                                .fill(Color.white.opacity(0.88))
                                .frame(width: max(3, geo.size.width * CGFloat(min(max(progress, 0), 1))))
                        }
                    }
                    .clipShape(Capsule(style: .continuous))
            }
            if let detail = transfer.detailText {
                Text(detail)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.64))
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(.top, closedNotchHeight.map { $0 + 6 } ?? 12)
        .padding(.horizontal, 18)
        .padding(.bottom, 12)
    }
}
