import AppKit
import AVFoundation
import ApplicationServices
import CoreGraphics
import Defaults
import Foundation
import Observation

/// Session state and handlers for the WebUI Onboarding flow (`?view=onboarding`).
@MainActor
struct OnboardingSessionState {
    var step: OnboardingStep = .welcome
    var analyticsContext = OnboardingAnalytics.SessionContext.preSession()
    var hasTrackedStart = false
    var didFinish = false
    var startedAt = Date()
    var stepViewedAt = Date()
    var completedStepKeys: Set<String> = []
    var userNavigatedBack = false
    var accessibilityPromptFired = false
    var inputMonitoringPromptFired = false
    var practiceOutcome: OnboardingPracticeOutcome? = nil
    var practiceTracker = OnboardingPracticeAttemptTracker()
    var skipDelayElapsed = false
    var agentAccessEnabled = true
    var lastObservedFailureCount = 0
    var lastPermissionSnapshot = OnboardingAnalytics.PermissionSnapshot(
        microphone: false,
        accessibility: false,
        inputMonitoring: false
    )
    var practiceDelayTask: Task<Void, Never>?
}

extension WebUIBridge {

    struct OnboardingPermissionsDTO: Encodable, Equatable {
        let microphone: Bool
        let microphoneNotDetermined: Bool
        let accessibility: Bool
        let accessibilityPromptFired: Bool
        let inputMonitoring: Bool
        let inputMonitoringPromptFired: Bool
        let allGranted: Bool
    }

    struct OnboardingModelDTO: Encodable, Equatable {
        let id: String
        let displayName: String
        let ready: Bool
        let isDownloading: Bool
        let progress: Double
        let statusText: String?
        let error: String?
    }

    struct OnboardingSnapshotDTO: Encodable, Equatable {
        let step: String
        let stepIndex: Int
        let totalSteps: Int
        let triggerKey: String
        let triggerKeyLabel: String
        let triggerShortName: String
        let hotkeyMode: String
        let triggerOptions: [TriggerOption]
        let fnFallbackReason: String?
        let selectedMic: String
        let availableMics: [Mic]
        let permissions: OnboardingPermissionsDTO
        let model: OnboardingModelDTO
        let isRecording: Bool
        let isFinishingCapture: Bool
        let practiceOutcome: String?
        let practicePreview: String?
        let deliveredAppName: String?
        let failedAttempts: Int
        let lastFailureWasMicrophoneStart: Bool
        let skipReason: String?
        let canContinuePractice: Bool
        let showsMicrophonePicker: Bool
        let detectedAgentClients: [String]
        let agentAccessEnabled: Bool
    }

    private struct OnboardingStepParams: Decodable {
        let step: String
    }

    private struct OnboardingPermissionParams: Decodable {
        let kind: String
    }

    private struct OnboardingTriggerParams: Decodable {
        let trigger: String
    }

    private struct OnboardingMicParams: Decodable {
        let selection: String
    }

    private struct OnboardingFinishParams: Decodable {
        var enableAgentAccess: Bool?
    }

    // MARK: Lifecycle & Session Setup

    func configureOnboarding(
        appState: AppState,
        initialStep: OnboardingStep,
        analyticsContext: OnboardingAnalytics.SessionContext
    ) {
        onboardingSession.practiceDelayTask?.cancel()
        onboardingSession = OnboardingSessionState(
            step: initialStep,
            analyticsContext: analyticsContext,
            startedAt: Date(),
            stepViewedAt: Date(),
            agentAccessEnabled: appState.settingsManager.onboardingCompleted
                ? (appState.settingsManager.mcpServerEnabled || appState.settingsManager.localAPIEnabled)
                : true,
            lastObservedFailureCount: appState.recordingStartFailureCount
        )
        if !onboardingSession.hasTrackedStart {
            onboardingSession.hasTrackedStart = true
            let perms = Self.currentPermissionsSnapshot()
            onboardingSession.lastPermissionSnapshot = perms
            appState.analyticsManager.capture(
                OnboardingAnalytics.Event.started.rawValue,
                properties: OnboardingAnalytics.properties(context: analyticsContext)
            )
            appState.analyticsManager.capture(
                OnboardingAnalytics.Event.permissionState.rawValue,
                properties: OnboardingAnalytics.properties(context: analyticsContext, additional: perms.properties)
            )
            appState.analyticsManager.capture(
                OnboardingAnalytics.Event.stepViewed.rawValue,
                properties: OnboardingAnalytics.properties(
                    context: analyticsContext,
                    additional: [
                        "step": initialStep.analyticsKey,
                        "step_id": initialStep.analyticsKey,
                    ]
                )
            )
        }
        if initialStep == .practice {
            armPracticeStep(appState: appState)
        }
    }

    func notifyOnboardingAbandonedIfNeeded() {
        guard onboardingSession.hasTrackedStart, !onboardingSession.didFinish, let appState else { return }
        appState.analyticsManager.capture(
            OnboardingAnalytics.Event.abandoned.rawValue,
            properties: OnboardingAnalytics.properties(
                context: onboardingSession.analyticsContext,
                additional: ["last_step_id": onboardingSession.step.analyticsKey]
            )
        )
    }

    func handleOnboarding(method: String, params: [String: Any]) async throws -> any Encodable {
        let appState = try requireAppState()

        switch method {
        case "onboarding.state":
            return makeOnboardingSnapshot(appState: appState)

        case "onboarding.setStep":
            let raw = try BridgeParams.decode(OnboardingStepParams.self, from: params, errorDescription: "onboarding.setStep needs step").step
            guard let target = OnboardingStep(analyticsKey: raw) else {
                throw BridgeError(errorDescription: "Unknown onboarding step \(raw)")
            }
            transitionOnboardingStep(to: target, appState: appState)
            let snap = makeOnboardingSnapshot(appState: appState)
            push("onboarding.changed", payload: snap)
            return snap

        case "onboarding.requestPermission":
            let kind = try BridgeParams.decode(OnboardingPermissionParams.self, from: params, errorDescription: "onboarding.requestPermission needs kind").kind
            switch kind {
            case "microphone":
                if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                    // React the moment the system prompt is answered instead of
                    // waiting for the next permission poll.
                    AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                        Task { @MainActor in
                            guard let self, let appState = self.appState else { return }
                            appState.refreshAudioInputStatus()
                            self.pollOnboardingPermissions(appState: appState)
                            self.push("onboarding.changed", payload: self.makeOnboardingSnapshot(appState: appState))
                        }
                    }
                } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(url)
                }
            case "accessibility":
                appState.analyticsManager.capture(
                    OnboardingAnalytics.Event.accessibilitySettingsOpened.rawValue,
                    properties: OnboardingAnalytics.properties(context: onboardingSession.analyticsContext)
                )
                if onboardingSession.accessibilityPromptFired {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                        NSWorkspace.shared.open(url)
                    }
                } else {
                    onboardingSession.accessibilityPromptFired = true
                    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                    _ = AXIsProcessTrustedWithOptions(options)
                }
            case "inputMonitoring":
                if onboardingSession.inputMonitoringPromptFired {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                        NSWorkspace.shared.open(url)
                    }
                } else {
                    onboardingSession.inputMonitoringPromptFired = true
                    _ = CGRequestListenEventAccess()
                }
            default:
                throw BridgeError(errorDescription: "Unknown permission kind \(kind)")
            }
            let snap = makeOnboardingSnapshot(appState: appState)
            push("onboarding.changed", payload: snap)
            return snap

        case "onboarding.selectTrigger":
            let raw = try BridgeParams.decode(OnboardingTriggerParams.self, from: params, errorDescription: "onboarding.selectTrigger needs trigger").trigger
            guard let trigger = HotkeyTrigger(rawValue: raw), trigger.isAllowedAsGlobalTrigger else {
                throw BridgeError(errorDescription: "Invalid hotkey trigger \(raw)")
            }
            // Same path as Settings, so alternate triggers and the hotkey
            // manager stay in sync with the new primary key.
            appState.selectPrimaryHotkeyTrigger(trigger)
            let snap = makeOnboardingSnapshot(appState: appState)
            push("onboarding.changed", payload: snap)
            return snap

        case "onboarding.selectMic":
            let selection = try BridgeParams.decode(OnboardingMicParams.self, from: params, errorDescription: "onboarding.selectMic needs selection").selection
            let settings = appState.settingsManager
            switch selection {
            case "automatic":
                settings.microphoneSelection = .automatic
            case "systemDefault":
                settings.microphoneSelection = .systemDefault
            default:
                settings.microphoneSelection = .device(selection)
            }
            appState.didChangeInputSelection()
            let snap = makeOnboardingSnapshot(appState: appState)
            push("onboarding.changed", payload: snap)
            return snap

        case "onboarding.downloadModel":
            let registry = appState.modelRegistry
            Task { @MainActor in
                try? await registry.prepareActive(source: .onboardingDownload)
            }
            let snap = makeOnboardingSnapshot(appState: appState)
            push("onboarding.changed", payload: snap)
            return snap

        case "onboarding.skipPractice":
            let skipReason = currentOnboardingSkipReason(appState: appState) ?? .timeout
            resolvePracticeOutcome(.skipped, skipReason: skipReason, appState: appState)
            let snap = makeOnboardingSnapshot(appState: appState)
            push("onboarding.changed", payload: snap)
            return snap

        case "onboarding.finish":
            let p = try BridgeParams.decode(OnboardingFinishParams.self, from: params)
            let enableAgents = p.enableAgentAccess ?? onboardingSession.agentAccessEnabled
            onboardingSession.agentAccessEnabled = enableAgents
            onboardingSession.didFinish = true
            onboardingSession.practiceDelayTask?.cancel()
            onboardingSession.practiceDelayTask = nil
            Defaults[.onboardingResumeStep] = ""
            let durationMs = max(0, Int(Date().timeIntervalSince(onboardingSession.startedAt) * 1000))
            appState.finishOnboarding(
                analyticsContext: onboardingSession.analyticsContext,
                totalDurationMs: durationMs,
                selectedTab: .home,
                enableAgentAccess: enableAgents
            )
            return OK(ok: true)

        default:
            throw BridgeError(errorDescription: "Unknown onboarding method \(method)")
        }
    }

    // MARK: Observation & Helpers

    func observeOnboarding(generation: UInt64) {
        guard lifecycle.isCurrent(generation: generation), let appState else { return }
        withObservationTracking {
            _ = appState.isRecording
            _ = appState.isFinishingCapture
            _ = appState.lastTranscriptionPreview
            _ = appState.recordingStartFailureCount
            _ = appState.modelRegistry.activeIsReady
            _ = appState.modelRegistry.isDownloading
            _ = appState.modelRegistry.downloadProgress
            _ = appState.modelRegistry.downloadError
            _ = appState.modelRegistry.preparationStatusText
            _ = appState.settingsManager.hotkeyTrigger
            _ = appState.settingsManager.hotkeyMode
            _ = appState.settingsManager.inputDeviceUID
            _ = appState.settingsManager.followSystemMicrophone
            _ = appState.audioInputDeviceManager.devices
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.lifecycle.isCurrent(generation: generation), let appState = self.appState else { return }
                self.reconcilePracticeTracking(appState: appState)
                self.push("onboarding.changed", payload: self.makeOnboardingSnapshot(appState: appState))
                self.observeOnboarding(generation: generation)
            }
        }

        if onboardingPollTask == nil {
            onboardingPollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(750))
                    guard let self, self.lifecycle.isCurrent(generation: generation), let appState = self.appState else { break }
                    self.pollOnboardingPermissions(appState: appState)
                }
            }
        }
    }

    private func pollOnboardingPermissions(appState: AppState) {
        let previous = onboardingSession.lastPermissionSnapshot
        let current = Self.currentPermissionsSnapshot()
        if current != previous {
            onboardingSession.lastPermissionSnapshot = current
            for granted in current.newlyGranted(comparedTo: previous) {
                _ = appState.hotkeyManager.refreshRegistration(promptIfNeeded: false)
                appState.analyticsManager.capture(
                    OnboardingAnalytics.Event.permissionGranted.rawValue,
                    properties: OnboardingAnalytics.properties(
                        context: onboardingSession.analyticsContext,
                        additional: [
                            "permission": granted.rawValue,
                            "step_elapsed_ms": max(0, Int(Date().timeIntervalSince(onboardingSession.stepViewedAt) * 1000)),
                        ]
                    )
                )
            }
            push("onboarding.changed", payload: makeOnboardingSnapshot(appState: appState))
        }
    }

    private func transitionOnboardingStep(to next: OnboardingStep, appState: AppState) {
        let current = onboardingSession.step
        guard next != current else { return }
        if next.rawValue > current.rawValue, !onboardingSession.completedStepKeys.contains(current.analyticsKey) {
            onboardingSession.completedStepKeys.insert(current.analyticsKey)
            appState.analyticsManager.capture(
                OnboardingAnalytics.Event.stepCompleted.rawValue,
                properties: OnboardingAnalytics.properties(
                    context: onboardingSession.analyticsContext,
                    additional: [
                        "duration_ms": max(0, Int(Date().timeIntervalSince(onboardingSession.stepViewedAt) * 1000)),
                        "step_id": current.analyticsKey,
                    ]
                )
            )
        }
        onboardingSession.userNavigatedBack = next.rawValue < current.rawValue
        onboardingSession.step = next
        onboardingSession.stepViewedAt = Date()
        Defaults[.onboardingResumeStep] = next.analyticsKey
        appState.analyticsManager.capture(
            OnboardingAnalytics.Event.stepViewed.rawValue,
            properties: OnboardingAnalytics.properties(
                context: onboardingSession.analyticsContext,
                additional: [
                    "step": next.analyticsKey,
                    "step_id": next.analyticsKey,
                ]
            )
        )
        if next == .practice {
            armPracticeStep(appState: appState)
        }
    }

    private func armPracticeStep(appState: AppState) {
        if onboardingSession.practiceOutcome == nil {
            // Start from a clean card: only a dictation made on this step shows
            // as the practice result, also for people who dictated before.
            appState.lastTranscriptionPreview = nil
            if appState.statsTracker.totalDictations > 0 {
                resolvePracticeOutcome(.alreadyActivated, skipReason: nil, appState: appState)
            }
        }
        appState.refreshAudioInputStatus()
        // Permissions granted moments ago must be live for the very first press.
        _ = appState.hotkeyManager.refreshRegistration(promptIfNeeded: false)
        onboardingSession.practiceDelayTask?.cancel()
        onboardingSession.skipDelayElapsed = false
        onboardingSession.practiceDelayTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: OnboardingPracticeGate.skipDelay)
            guard !Task.isCancelled, let self else { return }
            self.onboardingSession.skipDelayElapsed = true
            if let appState = self.appState {
                self.push("onboarding.changed", payload: self.makeOnboardingSnapshot(appState: appState))
            }
        }
    }

    private func reconcilePracticeTracking(appState: AppState) {
        guard onboardingSession.step == .practice else { return }
        if appState.recordingStartFailureCount > onboardingSession.lastObservedFailureCount {
            onboardingSession.lastObservedFailureCount = appState.recordingStartFailureCount
            onboardingSession.practiceTracker.recordStartFailure()
        }
        let isCapturing = appState.isRecording || appState.isFinishingCapture
        onboardingSession.practiceTracker.observe(
            isCapturing: isCapturing,
            hasTranscript: appState.lastTranscriptionPreview != nil
        )
        if appState.lastTranscriptionPreview != nil, onboardingSession.practiceOutcome == nil {
            resolvePracticeOutcome(.transcribed, skipReason: nil, appState: appState)
        }
    }

    private func resolvePracticeOutcome(
        _ outcome: OnboardingPracticeOutcome,
        skipReason: OnboardingPracticeSkipReason?,
        appState: AppState
    ) {
        guard onboardingSession.practiceOutcome == nil else { return }
        onboardingSession.practiceOutcome = outcome
        var properties = OnboardingPracticeGate.resolutionProperties(
            outcome: outcome,
            skipReason: skipReason,
            failedAttempts: onboardingSession.practiceTracker.failedAttempts
        )
        properties["total_dictations"] = appState.statsTracker.totalDictations
        properties["has_preview"] = appState.lastTranscriptionPreview != nil
        if let bundleId = appState.lastDictationTargetBundleId {
            properties["landed_target_profile"] = PerformanceExperiments.targetProfile(bundleId: bundleId)
            properties["landed_in_external_app"] = bundleId != Bundle.main.bundleIdentifier
        }
        appState.analyticsManager.capture(
            OnboardingAnalytics.Event.practiceResolved.rawValue,
            properties: OnboardingAnalytics.properties(
                context: onboardingSession.analyticsContext,
                additional: properties
            )
        )
    }

    private func currentOnboardingSkipReason(appState: AppState) -> OnboardingPracticeSkipReason? {
        OnboardingPracticeGate.skipReason(
            outcome: onboardingSession.practiceOutcome,
            modelDownloadFailed: appState.modelRegistry.downloadError != nil,
            failedAttempts: onboardingSession.practiceTracker.failedAttempts,
            skipDelayElapsed: onboardingSession.skipDelayElapsed
        )
    }

    private static func currentPermissionsSnapshot() -> OnboardingAnalytics.PermissionSnapshot {
        OnboardingAnalytics.PermissionSnapshot(
            microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            accessibility: AXIsProcessTrusted(),
            inputMonitoring: CGPreflightListenEventAccess()
        )
    }

    func makeOnboardingSnapshot(appState: AppState) -> OnboardingSnapshotDTO {
        let settings = appState.settingsManager
        let perms = Self.currentPermissionsSnapshot()
        let micNotDetermined = AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
        let activeModel = appState.modelRegistry.active
        let triggerOptions = HotkeyTrigger.presets.map {
            TriggerOption(id: $0.rawValue, label: $0.displayName)
        }
        let fnReason = settings.hotkeyTrigger == .fn ? HotkeyDiagnostics.current().fnFallbackReason : nil
        let selectedMic: String = {
            switch settings.microphoneSelection {
            case .automatic: return "automatic"
            case .systemDefault: return "systemDefault"
            case .device(let uid): return uid
            }
        }()
        let mics = appState.audioInputDeviceManager.devices.map { Mic(uid: $0.id, name: $0.name) }
        let deliveredAppName: String? = {
            guard let bundleId = appState.lastDictationTargetBundleId,
                  bundleId != Bundle.main.bundleIdentifier else {
                return nil
            }
            return appState.lastDictationTargetAppName
        }()
        let skipReason = currentOnboardingSkipReason(appState: appState)

        return OnboardingSnapshotDTO(
            step: onboardingSession.step.analyticsKey,
            stepIndex: onboardingSession.step.rawValue,
            totalSteps: OnboardingStep.allCases.count,
            triggerKey: settings.hotkeyTrigger.rawValue,
            triggerKeyLabel: settings.hotkeyTrigger.displayName,
            triggerShortName: settings.hotkeyTrigger.shortName,
            hotkeyMode: settings.hotkeyMode.rawValue,
            triggerOptions: triggerOptions,
            fnFallbackReason: fnReason,
            selectedMic: selectedMic,
            availableMics: mics,
            permissions: OnboardingPermissionsDTO(
                microphone: perms.microphone,
                microphoneNotDetermined: micNotDetermined,
                accessibility: perms.accessibility,
                accessibilityPromptFired: onboardingSession.accessibilityPromptFired,
                inputMonitoring: perms.inputMonitoring,
                inputMonitoringPromptFired: onboardingSession.inputMonitoringPromptFired,
                allGranted: perms.microphone && perms.accessibility && perms.inputMonitoring
            ),
            model: OnboardingModelDTO(
                id: activeModel?.id ?? "",
                displayName: activeModel?.displayName ?? "Speech Model",
                ready: appState.modelRegistry.activeIsReady,
                isDownloading: appState.modelRegistry.isDownloading,
                progress: appState.modelRegistry.downloadProgress,
                statusText: appState.modelRegistry.preparationStatusText,
                error: appState.modelRegistry.downloadError
            ),
            isRecording: appState.isRecording,
            isFinishingCapture: appState.isFinishingCapture,
            practiceOutcome: onboardingSession.practiceOutcome?.rawValue,
            practicePreview: appState.lastTranscriptionPreview,
            deliveredAppName: deliveredAppName,
            failedAttempts: onboardingSession.practiceTracker.failedAttempts,
            lastFailureWasMicrophoneStart: onboardingSession.practiceTracker.lastFailureWasMicrophoneStart,
            skipReason: skipReason?.rawValue,
            canContinuePractice: OnboardingPracticeGate.canContinue(outcome: onboardingSession.practiceOutcome),
            showsMicrophonePicker: OnboardingPracticeGate.showsMicrophonePicker(outcome: onboardingSession.practiceOutcome),
            detectedAgentClients: MCPManager.MCPClient.allCases.filter(\.isInstalled).map(\.rawValue),
            agentAccessEnabled: onboardingSession.agentAccessEnabled
        )
    }
}
