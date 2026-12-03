import SwiftUI

enum MobileTab: Hashable {
    case meetings
    case record
    case sync
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase

    let store: MobileMeetingStore
    let syncController: MobileSyncController
    let calendarService: MobileCalendarService
    let locationService: MobileLocationService
    let audioRecorder: MobileAudioRecorder
    let warmDictationManager: WarmDictationSessionManager
    @Binding var showingWarmReadySheet: Bool

    @State private var selectedTab: MobileTab = .meetings
    @State private var pendingCalendarMeeting: UpcomingCalendarMeeting?
    @State private var showingPairingSheet = false

    var body: some View {
        TabView(selection: $selectedTab) {
            MeetingsListView(
                store: store,
                syncController: syncController,
                calendarService: calendarService,
                onStartRecording: { upcoming in
                    pendingCalendarMeeting = upcoming
                    selectedTab = .record
                },
                onOpenPairing: {
                    showingPairingSheet = true
                },
                onOpenSync: {
                    selectedTab = .sync
                }
            )
            .tabItem {
                Label("Meetings", systemImage: "list.bullet.rectangle.portrait")
            }
            .tag(MobileTab.meetings)

            RecordMeetingView(
                store: store,
                syncController: syncController,
                calendarService: calendarService,
                locationService: locationService,
                recorder: audioRecorder,
                prefilledCalendarMeeting: $pendingCalendarMeeting,
                onSavedMeeting: { _ in
                    selectedTab = .meetings
                }
            )
            .tabItem {
                Label("Notes", systemImage: audioRecorder.isRecording ? "waveform" : "square.and.pencil")
            }
            .tag(MobileTab.record)

            SyncSettingsView(
                store: store,
                syncController: syncController,
                calendarService: calendarService,
                locationService: locationService,
                warmDictationManager: warmDictationManager,
                onOpenPairing: {
                    showingPairingSheet = true
                }
            )
            .tabItem {
                Label("Sync", systemImage: "arrow.triangle.2.circlepath")
            }
            .tag(MobileTab.sync)
        }
        .tint(RColor.ink)
        .onChange(of: selectedTab) { _, _ in
            RHaptics.selection()
        }
        .sheet(isPresented: $showingPairingSheet) {
            PairingView(syncController: syncController)
        }
        .sheet(isPresented: $showingWarmReadySheet) {
            WarmSessionReadySheet(manager: warmDictationManager)
        }
        .onAppear {
            warmDictationManager.setHostForeground(scenePhase == .active)
            syncController.startDiscovery()
            calendarService.refreshIfAuthorized()
            locationService.refreshAuthorizationStatus()
        }
        .onChange(of: scenePhase) { _, newPhase in
            warmDictationManager.setHostForeground(newPhase == .active)
            if newPhase == .active {
                syncController.handleForegroundActive()
                calendarService.refreshIfAuthorized()
                locationService.refreshAuthorizationStatus()
            }
        }
    }
}

// MARK: - Warm session handoff

/// Shown when `resonantmobile://dictate/warm` launches live voice typing or when the user
/// starts offline dictation for handoff to `ResonantKeyboard`.
private struct WarmSessionReadySheet: View {
    @Environment(\.dismiss) private var dismiss
    let manager: WarmDictationSessionManager

    @State private var detent: PresentationDetent = .height(420)
    @State private var isTesting = false
    @State private var testText = ""
    @FocusState private var testFieldFocused: Bool

    private enum Phase {
        case warming
        case listening
        case ready
        case failed(String)
    }

    private var phase: Phase {
        if let error = manager.lastError, !manager.isWarmSessionActive { return .failed(error) }
        if manager.isListening { return .listening }
        return manager.isWarmSessionActive ? .ready : .warming
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: RSpace.s4) {
                statusMark
                    .padding(.top, RSpace.s6)

                VStack(spacing: RSpace.s2) {
                    Text(title)
                        .font(.rTitle)
                        .tracking(-0.4)
                        .foregroundStyle(RColor.ink)
                        .multilineTextAlignment(.center)
                        .contentTransition(.opacity)
                    Text(message)
                        .font(.rCallout)
                        .foregroundStyle(isFailed ? RColor.liveText : RColor.ink2)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, RSpace.s6)

                if manager.isListening, !manager.livePartialTranscript.isEmpty {
                    Text(manager.livePartialTranscript)
                        .font(.rBody)
                        .foregroundStyle(RColor.ink)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .rWell(padding: RSpace.s3)
                        .padding(.horizontal, RSpace.s5)
                } else if !manager.isListening, let readyText = manager.lastDictationText, !readyText.isEmpty {
                    VStack(alignment: .leading, spacing: RSpace.s1) {
                        REyebrow("Ready to insert from keyboard")
                        Text(readyText)
                            .font(.rCallout)
                            .foregroundStyle(RColor.ink)
                            .lineLimit(3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .rWell(padding: RSpace.s3)
                    .padding(.horizontal, RSpace.s5)
                }

                if case .listening = phase {
                    ReturnGestureHint()
                        .padding(.horizontal, RSpace.s5)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                } else if case .ready = phase {
                    ReturnGestureHint()
                        .padding(.horizontal, RSpace.s5)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                if isTesting {
                    testField
                        .padding(.horizontal, RSpace.s5)
                        .transition(.opacity)
                }
            }

            Spacer(minLength: RSpace.s4)

            actions
                .padding(.horizontal, RSpace.s5)
                .padding(.bottom, RSpace.s4)
        }
        .frame(maxWidth: .infinity)
        .background(RColor.bg)
        .animation(.spring(response: 0.35, dampingFraction: 0.86), value: manager.isListening)
        .animation(.spring(response: 0.35, dampingFraction: 0.86), value: manager.isWarmSessionActive)
        .animation(.spring(response: 0.35, dampingFraction: 0.86), value: isTesting)
        .presentationDetents([.height(420), .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(24)
        .presentationBackground(RColor.bg)
        .onChange(of: manager.isWarmSessionActive) { _, active in
            if active { RHaptics.success() }
        }
        .onChange(of: manager.lastError) { _, error in
            if error != nil && !manager.isWarmSessionActive { RHaptics.error() }
        }
        .onAppear {
            if manager.isWarmSessionActive { RHaptics.success() }
        }
    }

    private var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    private var title: String {
        switch phase {
        case .warming: return "Starting offline dictation"
        case .listening: return "Listening offline"
        case .ready: return manager.lastDictationText != nil ? "Ready to insert" : "Offline dictation"
        case .failed: return "Voice typing didn’t start"
        }
    }

    private var message: String {
        switch phase {
        case .warming:
            return "Getting the microphone and on-device speech ready."
        case .listening:
            return "Keep speaking and switch back to your app to tap “Stop & insert” in Resonant Voice, or tap Stop here to save for 1-tap paste."
        case .ready:
            return "Tap Start dictating for live capture, or switch back and tap “Insert last dictation” in Resonant Voice (works even after iOS pauses this app)."
        case .failed(let error):
            return error
        }
    }

    @ViewBuilder
    private var statusMark: some View {
        ZStack {
            Circle()
                .fill(manager.isListening ? RColor.live.opacity(0.1) : RColor.bg2)
                .overlay(Circle().strokeBorder(manager.isListening ? RColor.live : RColor.line2, lineWidth: 1))
                .frame(width: 72, height: 72)

            switch phase {
            case .warming:
                ProgressView()
                    .controlSize(.regular)
                    .tint(RColor.ink2)
            case .listening:
                WarmPulseRing()
                Image(systemName: "mic.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(RColor.live)
            case .ready:
                Image(systemName: "mic.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(RColor.ink)
            case .failed:
                Image(systemName: "mic.slash")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(RColor.liveText)
            }
        }
        .frame(width: 96, height: 96)
        .accessibilityHidden(true)
    }

    private var testField: some View {
        VStack(alignment: .leading, spacing: RSpace.s2) {
            REyebrow("Try it here")
            TextField("Tap, switch to Resonant Voice, then the mic", text: $testText, axis: .vertical)
                .lineLimit(2...5)
                .font(.rBody)
                .focused($testFieldFocused)
                .padding(RSpace.s3)
                .background(RColor.bg2, in: RoundedRectangle(cornerRadius: RRadius.well, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: RRadius.well, style: .continuous)
                        .strokeBorder(testFieldFocused ? RColor.ink : RColor.line2, lineWidth: 1)
                )
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch phase {
        case .failed:
            HStack(spacing: RSpace.s2) {
                Button("Close") { dismiss() }
                    .buttonStyle(.resonant(.secondary, fullWidth: true))
                Button("Try again") {
                    RHaptics.start()
                    Task { _ = await manager.activateWarmSession(startListeningImmediately: true) }
                }
                .buttonStyle(.resonant(.primary, fullWidth: true))
            }
        case .listening:
            HStack(spacing: RSpace.s2) {
                Button("Stop & save") {
                    RHaptics.stop()
                    Task { await manager.stopInAppCapture() }
                }
                .buttonStyle(.resonant(.primary, fullWidth: true))

                Button("Cancel") {
                    RHaptics.tap()
                    Task { await manager.handleCancelDictationRequest() }
                }
                .buttonStyle(.resonant(.secondary, fullWidth: true))
            }
        default:
            HStack(spacing: RSpace.s2) {
                Button(isTesting ? "Hide test" : "Start dictating") {
                    if isTesting {
                        RHaptics.tap()
                        isTesting = false
                        detent = .height(420)
                        testFieldFocused = false
                    } else {
                        RHaptics.start()
                        Task { _ = await manager.startInAppCapture() }
                    }
                }
                .buttonStyle(.resonant(.primary, fullWidth: true))

                Button("Done") {
                    RHaptics.tap()
                    dismiss()
                }
                .buttonStyle(.resonant(.secondary, fullWidth: true))
            }
        }
    }
}

/// Slow breathing ring around the mic: "this is live in the background" without shouting.
private struct WarmPulseRing: View {
    @State private var expanded = false

    var body: some View {
        Circle()
            .strokeBorder(RColor.ink.opacity(0.18), lineWidth: 1)
            .frame(width: 72, height: 72)
            .scaleEffect(expanded ? 1.3 : 1)
            .opacity(expanded ? 0 : 1)
            .onAppear {
                withAnimation(.easeOut(duration: 1.8).repeatForever(autoreverses: false)) {
                    expanded = true
                }
            }
    }
}

/// Shows the two documented ways back to the previous app: the system "‹ App" breadcrumb in the
/// status bar and a right-swipe along the home indicator. The arrow drifts so the eye finds it.
private struct ReturnGestureHint: View {
    @State private var drift = false

    var body: some View {
        HStack(spacing: RSpace.s3) {
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(RColor.bg3)
                    .frame(width: 64, height: 6)
                Capsule()
                    .fill(RColor.ink)
                    .frame(width: 24, height: 6)
                    .offset(x: drift ? 40 : 0)
            }
            .frame(width: 64, height: 24)

            VStack(alignment: .leading, spacing: RSpace.half) {
                Text("Swipe right along the bottom edge")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(RColor.ink)
                Text("or tap ‹ in the top-left corner")
                    .font(.rCaption)
                    .foregroundStyle(RColor.ink3)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, RSpace.s4)
        .padding(.vertical, RSpace.s3)
        .background(RColor.bg2, in: RoundedRectangle(cornerRadius: RRadius.well, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: RRadius.well, style: .continuous)
                .strokeBorder(RColor.line, lineWidth: 1)
        )
        .onAppear {
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                drift = true
            }
        }
        .accessibilityElement(children: .combine)
    }
}
