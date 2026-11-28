@preconcurrency import AVFoundation
import Accelerate
import CoreMedia
import ObjCExceptionCatcher
import Observation
import SwiftUI

struct MicrophoneSettingsSection: View {
    @Environment(AppState.self) private var appState
    @State private var levelMonitor = MicrophoneInputLevelMonitor()

    private var monitoredDeviceUID: String? {
        guard !appState.isRecording,
              !appState.isFinishingCapture,
              appState.meetingRecorderManager?.isRecording != true,
              appState.meetingRecorderManager?.isStartingSession != true
        else { return nil }
        return appState.resolvedInputDevice?.id
    }

    private var displayedLevel: Float {
        if appState.isRecording {
            return max(0, appState.notchCoordinator.audioLevel)
        }
        return levelMonitor.level
    }

    var body: some View {
        @Bindable var settings = appState.settingsManager
        let manager = appState.audioInputDeviceManager
        SettingsCardSection("Microphone", footer: "Preferences stay on this Mac. Changes apply to the next recording.") {
            SettingsPickerRow("Input device", selection: $settings.microphoneSelection) {
                Text("Automatic (priority order)").tag(MicrophoneSelection.automatic)
                Text("Follow macOS").tag(MicrophoneSelection.systemDefault)
                if let uid = settings.inputDeviceUID, manager.device(with: uid) == nil {
                    Text("\(settings.microphoneDeviceNames[uid] ?? "Selected microphone") (Disconnected)")
                        .tag(MicrophoneSelection.device(uid))
                }
                ForEach(manager.devices.filter { !$0.requiresExplicitSelection }) { device in
                    Text(device.name + (manager.isLidClosed && device.isBuiltIn ? " (Lid closed)" : ""))
                        .tag(MicrophoneSelection.device(device.id))
                }
                Section("iPhone and virtual audio — select explicitly") {
                    ForEach(manager.devices.filter(\.requiresExplicitSelection)) { device in
                        Text(device.name).tag(MicrophoneSelection.device(device.id))
                    }
                }
            }
            .onChange(of: settings.microphoneSelection) { _, _ in appState.didChangeInputSelection() }

            SettingsRowDivider()
            SettingsValueRow(appState.isRecording ? "Recording with" : "Ready to use") {
                HStack(spacing: 10) {
                    Text((appState.isRecording ? appState.activeInputDeviceName : appState.resolvedInputDevice?.name) ?? "No microphone available")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("Refresh") { appState.refreshAudioInputStatus() }
                        .buttonStyle(.bordered)
                }
            }
            if appState.resolvedInputDevice != nil || appState.isRecording {
                SettingsRowDivider()
                SettingsValueRow("Input level") {
                    HStack(spacing: 10) {
                        MicrophoneSettingsLevelMeter(
                            level: displayedLevel,
                            isNoSignal: !appState.isRecording && levelMonitor.status == .noSignal
                        )
                        Text(inputLevelStatusText)
                            .font(.caption)
                            .foregroundStyle(inputLevelStatusColor)
                            .monospacedDigit()
                    }
                }
            }
            if let message = appState.inputRoutingMessage {
                SettingsSectionBody { Text(message).font(.caption).foregroundStyle(.secondary) }
            }
            SettingsRowDivider()
            SettingsSectionBody {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Microphone priority").font(.callout.weight(.medium))
                    Text("Automatic uses the first available microphone. New microphones are added at the bottom. The MacBook microphone is skipped while the lid is closed.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(Array(settings.microphonePriorityUIDs.enumerated()), id: \.element) { index, uid in
                        priorityRow(uid: uid, index: index)
                    }
                }
            }
        }
        .onAppear { appState.refreshAudioInputStatus() }
        .task(id: monitoredDeviceUID) {
            await levelMonitor.run(deviceUID: monitoredDeviceUID) { active in
                appState.setSettingsMicrophoneMeterActive(active)
            }
        }
        .onDisappear {
            levelMonitor.stop()
        }
    }

    private var inputLevelStatusText: String {
        if appState.isRecording {
            return displayedLevel >= 0.035 ? "Picking up audio" : "No audio yet"
        }
        switch levelMonitor.status {
        case .idle:
            return "Speak to test…"
        case .permissionRequired:
            return "Allow mic access to test"
        case .pickingUpAudio:
            return "Picking up audio"
        case .noSignal:
            return "No sound detected"
        case .unavailable:
            return "Could not open mic"
        }
    }

    private var inputLevelStatusColor: Color {
        if appState.isRecording {
            return displayedLevel >= 0.035 ? .green : .orange
        }
        switch levelMonitor.status {
        case .pickingUpAudio:
            return .green
        case .noSignal, .unavailable:
            return .orange
        case .idle, .permissionRequired:
            return .secondary
        }
    }

    private func priorityRow(uid: String, index: Int) -> some View {
        let settings = appState.settingsManager
        let device = appState.audioInputDeviceManager.device(with: uid)
        let name = settings.microphoneDeviceNames[uid] ?? "Microphone"
        return HStack(spacing: 10) {
            Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary).frame(width: 20)
            Text(name).lineLimit(1)
            if device == nil {
                Text("Disconnected").font(.caption).foregroundStyle(.secondary)
            } else if device?.isBuiltIn == true && appState.audioInputDeviceManager.isLidClosed {
                Text("Lid closed").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { move(uid: uid, by: -1) } label: { Image(systemName: "arrow.up") }
                .disabled(index == 0).accessibilityLabel("Move \(name) up")
            Button { move(uid: uid, by: 1) } label: { Image(systemName: "arrow.down") }
                .disabled(index == settings.microphonePriorityUIDs.count - 1)
                .accessibilityLabel("Move \(name) down")
            if device == nil {
                Button {
                    settings.microphonePriorityUIDs.removeAll { $0 == uid }
                    settings.microphoneDeviceNames.removeValue(forKey: uid)
                    if settings.inputDeviceUID == uid { settings.microphoneSelection = .automatic }
                    appState.didChangeInputSelection()
                } label: { Text("Forget").frame(width: 52) }
                .accessibilityLabel("Forget \(name)")
            } else {
                Color.clear.frame(width: 52, height: 1).accessibilityHidden(true)
            }
        }
        .font(.callout)
        .buttonStyle(.borderless)
    }

    private func move(uid: String, by offset: Int) {
        let settings = appState.settingsManager
        guard let index = settings.microphonePriorityUIDs.firstIndex(of: uid),
              settings.microphonePriorityUIDs.indices.contains(index + offset) else { return }
        settings.microphonePriorityUIDs.swapAt(index, index + offset)
        appState.didChangeInputSelection()
    }
}

private struct MicrophoneSettingsLevelMeter: View {
    let level: Float
    let isNoSignal: Bool

    private static let barCount = 12

    var body: some View {
        let clamped = max(0, min(1, level.isFinite ? level : 0))
        let litBars = clamped > 0.005
            ? max(1, Int((min(1, clamped.squareRoot() * 1.45) * Float(Self.barCount)).rounded()))
            : 0
        HStack(spacing: 2) {
            ForEach(0..<Self.barCount, id: \.self) { index in
                Capsule(style: .continuous)
                    .fill(barColor(index: index, litBars: litBars))
                    .frame(width: 3, height: 12)
            }
        }
        .animation(.linear(duration: 0.08), value: litBars)
        .accessibilityHidden(true)
    }

    private func barColor(index: Int, litBars: Int) -> Color {
        guard index < litBars else {
            return isNoSignal ? Color.orange.opacity(0.22) : Color.primary.opacity(0.12)
        }
        if index >= Self.barCount - 2 { return .orange }
        return .green
    }
}

/// Lightweight live input meter for Settings -> Microphone.
/// Serializes AVCaptureDeviceInput lifecycle on `AudioCaptureHardwareCoordinator.lifecycleQueue`
/// so it never races `AudioRecorder` or meeting capture on the shared AVCaptureDevice.
@MainActor
@Observable
final class MicrophoneInputLevelMonitor {
    enum Status: Equatable {
        case idle
        case permissionRequired
        case pickingUpAudio
        case noSignal
        case unavailable
    }

    private(set) var level: Float = 0
    private(set) var status: Status = .idle

    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored nonisolated(unsafe) private var onCaptureActivityChange: (@MainActor @Sendable (Bool) -> Void)?
    @ObservationIgnored nonisolated(unsafe) private var sessionQueueOnly: AVCaptureSession?
    @ObservationIgnored nonisolated(unsafe) private var inputQueueOnly: AVCaptureDeviceInput?
    @ObservationIgnored nonisolated(unsafe) private var delegateQueueOnly: SampleDelegate?
    @ObservationIgnored private let sampleState = SampleState()

    static let audibleThreshold: Float = 0.035
    static let silenceTimeoutSeconds: TimeInterval = 2.0
    static let audibleGraceSeconds: TimeInterval = 3.0

    static func resolvedStatus(
        normalizedLevel: Float,
        now: TimeInterval,
        startedAt: TimeInterval,
        lastAudibleUptime: TimeInterval?,
        lastNonZeroUptime: TimeInterval?
    ) -> Status {
        if normalizedLevel >= audibleThreshold {
            return .pickingUpAudio
        }
        if let lastAudibleUptime, now - lastAudibleUptime < audibleGraceSeconds {
            return .pickingUpAudio
        }
        let silenceOrigin = lastNonZeroUptime ?? startedAt
        if now - silenceOrigin >= silenceTimeoutSeconds {
            return .noSignal
        }
        return .idle
    }

    func run(
        deviceUID: String?,
        onCaptureActivityChange: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) async {
        self.onCaptureActivityChange = onCaptureActivityChange
        stop()
        guard let deviceUID else { return }
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            status = .permissionRequired
            return
        }

        generation &+= 1
        let currentGeneration = generation
        let state = sampleState
        state.reset()
        level = 0
        status = .idle
        // Claim local capture ownership before opening hardware so CoreAudio's
        // runningSomewhere signal cannot trigger meeting auto-start.
        onCaptureActivityChange?(true)

        let started: Bool = await withCheckedContinuation { continuation in
            AudioCaptureHardwareCoordinator.lifecycleQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: false)
                    return
                }
                self.teardownOnLifecycleQueue()
                guard let device = AudioInputDeviceManager.resolveCaptureDevice(uid: deviceUID) else {
                    continuation.resume(returning: false)
                    return
                }
                var input: AVCaptureDeviceInput?
                let exception = ObjCTryCatch {
                    input = try? AVCaptureDeviceInput(device: device)
                }
                guard exception == nil, let input else {
                    continuation.resume(returning: false)
                    return
                }
                let session = AVCaptureSession()
                let output = AVCaptureAudioDataOutput()
                let settingsException = ObjCTryCatch {
                    output.audioSettings = [
                        AVFormatIDKey: Int(kAudioFormatLinearPCM),
                        AVSampleRateKey: 16_000.0,
                        AVNumberOfChannelsKey: 1,
                        AVLinearPCMBitDepthKey: 16,
                        AVLinearPCMIsFloatKey: false,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false,
                    ]
                }
                guard settingsException == nil else {
                    continuation.resume(returning: false)
                    return
                }
                let delegate = SampleDelegate(state: state)
                let sampleQueue = DispatchQueue(label: "com.resonance.resonant.settings-mic-meter", qos: .utility)
                output.setSampleBufferDelegate(delegate, queue: sampleQueue)

                session.beginConfiguration()
                guard session.canAddInput(input), session.canAddOutput(output) else {
                    session.commitConfiguration()
                    continuation.resume(returning: false)
                    return
                }
                session.addInput(input)
                session.addOutput(output)
                session.commitConfiguration()
                session.startRunning()
                guard session.isRunning else {
                    continuation.resume(returning: false)
                    return
                }

                self.sessionQueueOnly = session
                self.inputQueueOnly = input
                self.delegateQueueOnly = delegate
                continuation.resume(returning: true)
            }
        }

        // Only the active generation may tear down; a replacement run already
        // queued teardown of our session and owns the monitor now.
        guard generation == currentGeneration else { return }
        guard !Task.isCancelled else {
            stop()
            return
        }
        guard started else {
            stop(preservingStatus: .unavailable)
            return
        }

        let startedAt = ProcessInfo.processInfo.systemUptime
        var lastAudibleUptime: TimeInterval?

        while !Task.isCancelled, generation == currentGeneration {
            let snapshot = state.consumeSnapshot()
            let normalized = AudioRecorder.normalizedAudioPower(snapshot.averagePowerDb)
            level = normalized
            let now = ProcessInfo.processInfo.systemUptime
            if normalized >= Self.audibleThreshold {
                lastAudibleUptime = now
            }
            status = Self.resolvedStatus(
                normalizedLevel: normalized,
                now: now,
                startedAt: startedAt,
                lastAudibleUptime: lastAudibleUptime,
                lastNonZeroUptime: snapshot.lastNonZeroUptime
            )
            try? await Task.sleep(for: .milliseconds(100))
        }

        if generation == currentGeneration {
            stop()
        }
    }

    func stop(preservingStatus finalStatus: Status = .idle) {
        generation &+= 1
        let stopGeneration = generation
        level = 0
        status = finalStatus
        let notify = onCaptureActivityChange
        AudioCaptureHardwareCoordinator.lifecycleQueue.async { [weak self] in
            self?.teardownOnLifecycleQueue()
            // Release meeting-automation suppression only after the capture
            // session has actually stopped on the hardware lifecycle queue.
            Task { @MainActor [weak self] in
                guard let self, self.generation == stopGeneration else { return }
                notify?(false)
            }
        }
    }

    deinit {
        let session = sessionQueueOnly
        let input = inputQueueOnly
        let delegate = delegateQueueOnly
        let notify = onCaptureActivityChange
        guard session != nil || input != nil || delegate != nil || notify != nil else { return }
        AudioCaptureHardwareCoordinator.lifecycleQueue.async {
            if let session, session.isRunning {
                session.stopRunning()
            }
            withExtendedLifetime((session, input, delegate)) {}
            Task { @MainActor in
                notify?(false)
            }
        }
    }

    nonisolated private func teardownOnLifecycleQueue() {
        if let session = sessionQueueOnly, session.isRunning {
            session.stopRunning()
        }
        sessionQueueOnly = nil
        inputQueueOnly = nil
        delegateQueueOnly = nil
    }

    private final class SampleState: @unchecked Sendable {
        struct Snapshot {
            let averagePowerDb: Float
            let lastNonZeroUptime: TimeInterval?
        }

        private let lock = NSLock()
        private var squaredSum: Double = 0
        private var sampleCount = 0
        private var lastNonZeroUptime: TimeInterval?

        func reset() {
            lock.withLock {
                squaredSum = 0
                sampleCount = 0
                lastNonZeroUptime = nil
            }
        }

        func append(_ samples: UnsafeBufferPointer<Int16>, arrivalUptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            guard let base = samples.baseAddress, !samples.isEmpty else { return }
            var floats = [Float](repeating: 0, count: samples.count)
            vDSP_vflt16(base, 1, &floats, 1, vDSP_Length(samples.count))
            var sumSq: Float = 0
            vDSP_svesq(floats, 1, &sumSq, vDSP_Length(samples.count))
            let normalizedSq = Double(sumSq) / (32_768.0 * 32_768.0)
            lock.withLock {
                squaredSum += normalizedSq
                sampleCount += samples.count
                if normalizedSq > 0 { lastNonZeroUptime = arrivalUptime }
            }
        }

        func consumeSnapshot() -> Snapshot {
            lock.withLock {
                defer {
                    squaredSum = 0
                    sampleCount = 0
                }
                let db: Float
                if sampleCount > 0, squaredSum > 0 {
                    db = max(-160, Float(10 * log10(squaredSum / Double(sampleCount))))
                } else {
                    db = -160
                }
                return Snapshot(averagePowerDb: db, lastNonZeroUptime: lastNonZeroUptime)
            }
        }
    }

    private final class SampleDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
        let state: SampleState
        init(state: SampleState) { self.state = state }

        func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
            guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
            var lengthAtOffset = 0
            var totalLength = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(
                block,
                atOffset: 0,
                lengthAtOffsetOut: &lengthAtOffset,
                totalLengthOut: &totalLength,
                dataPointerOut: &dataPointer
            ) == kCMBlockBufferNoErr, totalLength >= MemoryLayout<Int16>.size else { return }
            let count = totalLength / MemoryLayout<Int16>.size
            if let dataPointer, lengthAtOffset >= totalLength {
                dataPointer.withMemoryRebound(to: Int16.self, capacity: count) { ptr in
                    state.append(UnsafeBufferPointer(start: ptr, count: count))
                }
            } else {
                var samples = [Int16](repeating: 0, count: count)
                let copyStatus = samples.withUnsafeMutableBytes { raw in
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Int16>.size, destination: raw.baseAddress!)
                }
                guard copyStatus == kCMBlockBufferNoErr else { return }
                samples.withUnsafeBufferPointer { state.append($0) }
            }
        }
    }
}
