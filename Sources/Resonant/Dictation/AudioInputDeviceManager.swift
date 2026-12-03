import AVFoundation
import CoreAudio
import Observation

struct AudioInputDevice: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let isSystemDefault: Bool
    let isBuiltIn: Bool
    var isVirtual: Bool = false
    /// iPhone/iPad microphones exposed through Continuity. macOS can promote
    /// them to the default input whenever a phone is nearby.
    var isContinuity: Bool = false
    var isAvailable: Bool = true

    /// Virtual and Continuity inputs are only used when chosen by name.
    var requiresExplicitSelection: Bool { isVirtual || isContinuity }
}

/// AVFoundation/CoreAudio discovery can block in the system audio service.
/// Keep it off the main actor and serialize scans across capture owners.
private actor AudioInputDiscovery {
    struct Snapshot: Sendable {
        let devices: [AudioInputDevice]
        let isLidClosed: Bool
    }

    static let shared = AudioInputDiscovery()
    private let deviceProvider: @Sendable () -> [AudioInputDevice]
    private let lidStateProvider: @Sendable () -> Bool

    init(
        deviceProvider: @escaping @Sendable () -> [AudioInputDevice] = { AudioInputDeviceManager.availableDevices() },
        lidStateProvider: @escaping @Sendable () -> Bool = { MicrophoneLidObserver.readLidClosed() ?? false }
    ) {
        self.deviceProvider = deviceProvider
        self.lidStateProvider = lidStateProvider
    }

    func snapshot() -> Snapshot {
        Snapshot(devices: deviceProvider(), isLidClosed: lidStateProvider())
    }
}

@MainActor
@Observable
final class AudioInputDeviceManager {

    private(set) var devices: [AudioInputDevice] = []
    private(set) var isLidClosed = false
    private(set) var hasRefreshed = false

    /// Published only after the newest requested scan has finished.
    var onSnapshotChanged: (() -> Void)?

    /// Fires on the main actor whenever the system reports a hardware change
    /// (USB mic plugged/unplugged, Bluetooth connect/disconnect, default input switch).
    /// Subscribers can invalidate cached device handles or warm capture sessions.
    var onHardwareChange: (() -> Void)?

    private var listenersInstalled = false
    private var devicesListener: AudioObjectPropertyListenerBlock?
    private var defaultInputListener: AudioObjectPropertyListenerBlock?
    @ObservationIgnored private let discovery: AudioInputDiscovery
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var needsRefresh = false
    @ObservationIgnored private var pendingHardwareChange = false

    init(
        deviceProvider: (@Sendable () -> [AudioInputDevice])? = nil,
        lidStateProvider: (@Sendable () -> Bool)? = nil,
        observeHardware: Bool = true
    ) {
        if deviceProvider == nil, lidStateProvider == nil {
            discovery = .shared
        } else {
            discovery = AudioInputDiscovery(
                deviceProvider: deviceProvider ?? { Self.availableDevices() },
                lidStateProvider: lidStateProvider ?? { MicrophoneLidObserver.readLidClosed() ?? false }
            )
        }
        requestRefresh()
        if observeHardware { installHardwareListeners() }
    }

    /// UI callers use the current snapshot while discovery runs. A burst of
    /// hardware notifications causes at most one follow-up scan; a result
    /// superseded during discovery is never published or used for recovery.
    func requestRefresh(hardwareChanged: Bool = false) {
        needsRefresh = true
        pendingHardwareChange = pendingHardwareChange || hardwareChanged
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            guard let self else { return }
            while self.needsRefresh {
                self.needsRefresh = false
                let snapshot = await self.discovery.snapshot()
                guard !self.needsRefresh else { continue }
                self.devices = snapshot.devices
                self.isLidClosed = snapshot.isLidClosed
                self.hasRefreshed = true
                self.onSnapshotChanged?()
                if self.pendingHardwareChange {
                    self.pendingHardwareChange = false
                    self.onHardwareChange?()
                }
            }
            self.refreshTask = nil
        }
    }

    /// Capture starts await a fresh route without blocking keyboard/UI work.
    func refresh() async {
        requestRefresh()
        await refreshTask?.value
    }

    func candidates(using settings: SettingsManager, excluding: Set<String> = []) -> [AudioInputDevice] {
        return MicrophoneRoutingPolicy.candidates(
            devices: devices, selection: settings.microphoneSelection,
            priorityUIDs: settings.microphonePriorityUIDs, lidClosed: isLidClosed, excluding: excluding
        )
    }

    /// For capture owners outside AppState, resolve the same policy against a
    /// fresh hardware snapshot. A missing route must not become OS-default capture.
    static func configuredDevice(using settings: SettingsManager, systemDefault: Bool = false) async -> AudioInputDevice? {
        await configuredCandidates(using: settings, selection: systemDefault ? .systemDefault : nil).first
    }

    static func configuredCandidates(
        using settings: SettingsManager,
        selection: MicrophoneSelection? = nil,
        excluding: Set<String> = []
    ) async -> [AudioInputDevice] {
        let snapshot = await AudioInputDiscovery.shared.snapshot()
        return MicrophoneRoutingPolicy.candidates(
            devices: snapshot.devices,
            selection: selection ?? settings.microphoneSelection,
            priorityUIDs: settings.microphonePriorityUIDs,
            lidClosed: snapshot.isLidClosed,
            excluding: excluding
        )
    }

    /// Resolves the microphone to capture during a meeting:
    /// 1. Explicit user choice when `settings.meetingUseSelectedMicrophone == true`
    ///    (honoring named device, Automatic priority order, or System Default).
    /// 2. Actively running physical non-virtual input device (where the call app is capturing audio),
    ///    preferring an actively running external/headset/USB mic or the system default when multiple run.
    /// 3. Fallback to system default / configured candidate.
    static func resolveMeetingMicrophone(
        using settings: SettingsManager,
        runningDeviceUIDs: [String] = CoreAudioMeetingAudioSignalSource.runningInputDeviceUIDs(),
        excluding: Set<String> = []
    ) async -> AudioInputDevice? {
        let snapshot = await AudioInputDiscovery.shared.snapshot()
        let defaultUID = snapshot.devices.first(where: \.isSystemDefault)?.id
        return resolveMeetingMicrophone(
            devices: snapshot.devices,
            defaultUID: defaultUID,
            selectedUID: settings.inputDeviceUID,
            useSelectedMicrophone: settings.meetingUseSelectedMicrophone,
            runningDeviceUIDs: runningDeviceUIDs,
            priorityUIDs: settings.microphonePriorityUIDs,
            lidClosed: snapshot.isLidClosed,
            excluding: excluding,
            selection: settings.microphoneSelection
        )
    }

    nonisolated static func resolveMeetingMicrophone(
        devices: [AudioInputDevice],
        defaultUID: String?,
        selectedUID: String?,
        useSelectedMicrophone: Bool,
        runningDeviceUIDs: [String],
        priorityUIDs: [String] = [],
        lidClosed: Bool = false,
        excluding: Set<String> = [],
        selection: MicrophoneSelection? = nil
    ) -> AudioInputDevice? {
        let available = devices.filter {
            $0.isAvailable && !(lidClosed && $0.isBuiltIn) && !excluding.contains($0.id)
        }

        // 1. Honor the explicit meeting microphone preference when enabled.
        if useSelectedMicrophone {
            let effectiveSelection = selection ?? (selectedUID.map { .device($0) } ?? .automatic)
            switch effectiveSelection {
            case .device(let uid):
                if let selected = available.first(where: { $0.id == uid }) {
                    return selected
                }
            case .automatic:
                if let prioritized = MicrophoneRoutingPolicy.candidates(
                    devices: devices,
                    selection: .automatic,
                    priorityUIDs: priorityUIDs,
                    lidClosed: lidClosed,
                    excluding: excluding
                ).first {
                    return prioritized
                }
            case .systemDefault:
                if let sysDefault = MicrophoneRoutingPolicy.candidates(
                    devices: devices,
                    selection: .systemDefault,
                    priorityUIDs: priorityUIDs,
                    lidClosed: lidClosed,
                    excluding: excluding
                ).first {
                    return sysDefault
                }
            }
        }

        // 2. Actively running physical non-virtual input device.
        if let runningDevice = preferredRunningPhysicalDevice(
            from: available,
            runningDeviceUIDs: runningDeviceUIDs,
            defaultUID: defaultUID,
            priorityUIDs: priorityUIDs
        ) {
            return runningDevice
        }

        // 3. Fallback to system default / configured candidate.
        if let defaultDevice = available.first(where: {
            isSystemDefaultDevice($0, defaultUID: defaultUID) && !$0.requiresExplicitSelection
        }) {
            return defaultDevice
        }

        return MicrophoneRoutingPolicy.candidates(
            devices: devices,
            selection: .systemDefault,
            priorityUIDs: priorityUIDs,
            lidClosed: lidClosed,
            excluding: excluding
        ).first
    }

    /// Evaluates whether an active unpaused auto-mode meeting should switch
    /// to another actively running physical microphone.
    static func resolveAutoSwitchMeetingMicrophone(
        using settings: SettingsManager,
        currentMicrophoneUID: String?,
        previousRunningDeviceUIDs: Set<String>,
        currentRunningDeviceUIDs: [String],
        micIsSilent: Bool
    ) async -> AudioInputDevice? {
        guard !settings.meetingUseSelectedMicrophone else { return nil }
        let snapshot = await AudioInputDiscovery.shared.snapshot()
        let defaultUID = snapshot.devices.first(where: \.isSystemDefault)?.id
        return resolveAutoSwitchMeetingMicrophone(
            devices: snapshot.devices,
            defaultUID: defaultUID,
            useSelectedMicrophone: settings.meetingUseSelectedMicrophone,
            currentMicrophoneUID: currentMicrophoneUID,
            previousRunningDeviceUIDs: previousRunningDeviceUIDs,
            currentRunningDeviceUIDs: currentRunningDeviceUIDs,
            micIsSilent: micIsSilent,
            priorityUIDs: settings.microphonePriorityUIDs,
            lidClosed: snapshot.isLidClosed
        )
    }

    nonisolated static func resolveAutoSwitchMeetingMicrophone(
        devices: [AudioInputDevice],
        defaultUID: String?,
        useSelectedMicrophone: Bool,
        currentMicrophoneUID: String?,
        previousRunningDeviceUIDs: Set<String>,
        currentRunningDeviceUIDs: [String],
        micIsSilent: Bool,
        priorityUIDs: [String] = [],
        lidClosed: Bool = false
    ) -> AudioInputDevice? {
        guard !useSelectedMicrophone else { return nil }

        let available = devices.filter {
            $0.isAvailable && !(lidClosed && $0.isBuiltIn) && !$0.isVirtual
        }

        // Priority A: A physical non-virtual device other than our current mic just became active.
        let newlyRunning = currentRunningDeviceUIDs.filter {
            !previousRunningDeviceUIDs.contains($0) && $0 != currentMicrophoneUID
        }
        if !newlyRunning.isEmpty,
           let candidate = preferredRunningPhysicalDevice(
               from: available,
               runningDeviceUIDs: newlyRunning,
               defaultUID: defaultUID,
               priorityUIDs: priorityUIDs
           ),
           candidate.id != currentMicrophoneUID {
            return candidate
        }

        // Priority B: Current mic is silent while another physical non-virtual mic is actively running.
        if micIsSilent {
            let otherRunning = currentRunningDeviceUIDs.filter { $0 != currentMicrophoneUID }
            if let candidate = preferredRunningPhysicalDevice(
                from: available,
                runningDeviceUIDs: otherRunning,
                defaultUID: defaultUID,
                priorityUIDs: priorityUIDs
            ),
            candidate.id != currentMicrophoneUID {
                return candidate
            }
        }

        // Priority C: Currently capturing built-in while an external physical mic is actively running.
        if let currentDevice = available.first(where: { $0.id == currentMicrophoneUID }),
           currentDevice.isBuiltIn,
           let candidate = preferredRunningPhysicalDevice(
               from: available,
               runningDeviceUIDs: currentRunningDeviceUIDs,
               defaultUID: defaultUID,
               priorityUIDs: priorityUIDs
           ),
           candidate.id != currentMicrophoneUID,
           !candidate.isBuiltIn,
           !candidate.isContinuity {
            return candidate
        }

        return nil
    }

    private nonisolated static func preferredRunningPhysicalDevice(
        from available: [AudioInputDevice],
        runningDeviceUIDs: [String],
        defaultUID: String?,
        priorityUIDs: [String]
    ) -> AudioInputDevice? {
        let runningSet = Set(runningDeviceUIDs)
        guard !runningSet.isEmpty else { return nil }

        let runningPhysical = available.filter { !$0.isVirtual && runningSet.contains($0.id) }
        guard !runningPhysical.isEmpty else { return nil }

        let priorityOrder = Dictionary(uniqueKeysWithValues: priorityUIDs.enumerated().map { ($1, $0) })

        return runningPhysical.sorted { lhs, rhs in
            let lhsExternal = !lhs.isBuiltIn && !lhs.isContinuity
            let rhsExternal = !rhs.isBuiltIn && !rhs.isContinuity
            if lhsExternal != rhsExternal { return lhsExternal }

            let lhsDefault = isSystemDefaultDevice(lhs, defaultUID: defaultUID)
            let rhsDefault = isSystemDefaultDevice(rhs, defaultUID: defaultUID)
            if lhsDefault != rhsDefault { return lhsDefault }

            if lhs.isContinuity != rhs.isContinuity { return !lhs.isContinuity }

            let lhsPriority = priorityOrder[lhs.id] ?? Int.max
            let rhsPriority = priorityOrder[rhs.id] ?? Int.max
            if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }

            return lhs.id < rhs.id
        }.first
    }

    private nonisolated static func isSystemDefaultDevice(
        _ device: AudioInputDevice,
        defaultUID: String?
    ) -> Bool {
        if let defaultUID {
            return device.id == defaultUID
        }
        return device.isSystemDefault
    }

    private func installHardwareListeners() {
        guard !listenersInstalled else { return }
        listenersInstalled = true

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.requestRefresh(hardwareChanged: true)
            }
        }

        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddr,
            nil,
            block
        )
        devicesListener = block

        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr,
            nil,
            block
        )
        defaultInputListener = block
    }


    func containsDevice(with uid: String?) -> Bool {
        guard let uid else { return true }
        return devices.contains(where: { $0.id == uid })
    }

    func device(with uid: String?) -> AudioInputDevice? {
        guard let uid else { return nil }
        return devices.first(where: { $0.id == uid })
    }

    nonisolated static func resolveCaptureDevice(uid: String?) -> AVCaptureDevice? {
        let devices = captureDevices()
        if let uid {
            // The caller owns fallback policy. Never silently record a different
            // (possibly virtual or lid-disabled) input after a hot-unplug race.
            guard let device = devices.first(where: { $0.uniqueID == uid && $0.isConnected && !$0.isSuspended }) else {
                return nil
            }
            let metadata = inputDeviceMetadata()[uid]
            if metadata?.isAlive == false { return nil }
            if MicrophoneLidObserver.readLidClosed() == true,
               metadata?.transport == kAudioDeviceTransportTypeBuiltIn { return nil }
            return device
        }

        return AVCaptureDevice.default(for: .audio) ?? devices.first
    }

    fileprivate nonisolated static func availableDevices() -> [AudioInputDevice] {
        let defaultUID = AVCaptureDevice.default(for: .audio)?.uniqueID
        let metadataByUID = inputDeviceMetadata()

        return captureDevices().map { device in
            let metadata = metadataByUID[device.uniqueID]
            let transport = metadata?.transport
            let isAlive = metadata?.isAlive ?? true
            return AudioInputDevice(
                id: device.uniqueID,
                name: device.localizedName,
                isSystemDefault: device.uniqueID == defaultUID,
                isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn,
                isVirtual: transport == kAudioDeviceTransportTypeVirtual
                    || transport == kAudioDeviceTransportTypeAggregate,
                // Continuity mics carry the owner's device name ("TMS Microphone"),
                // so identify them by transport, with the model ID as a backstop.
                isContinuity: transport == kAudioDeviceTransportTypeContinuityCaptureWired
                    || transport == kAudioDeviceTransportTypeContinuityCaptureWireless
                    || device.modelID.hasPrefix("iPhone") || device.modelID.hasPrefix("iPad"),
                isAvailable: device.isConnected && !device.isSuspended && isAlive
            )
        }
    }

    private nonisolated static func captureDevices() -> [AVCaptureDevice] {
        let discoverySession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone],
            mediaType: .audio,
            position: .unspecified
        )

        return discoverySession.devices.sorted {
            $0.localizedName.localizedCaseInsensitiveCompare($1.localizedName) == .orderedAscending
        }
    }

    private struct CoreAudioInputMetadata {
        let transport: UInt32?
        let isAlive: Bool
    }

    /// CoreAudio reports the laptop's internal microphone array via
    /// `kAudioDevicePropertyTransportType == kAudioDeviceTransportTypeBuiltIn`
    /// and liveness via `kAudioDevicePropertyDeviceIsAlive`.
    /// More reliable than uniqueID prefix matching, which varies across hardware generations.
    private nonisolated static func inputDeviceMetadata() -> [String: CoreAudioInputMetadata] {
        var metadata: [String: CoreAudioInputMetadata] = [:]
        for deviceID in inputCapableDeviceIDs() {
            guard let uid = deviceUID(for: deviceID) else {
                continue
            }
            metadata[uid] = CoreAudioInputMetadata(
                transport: transportType(for: deviceID),
                isAlive: isDeviceAlive(for: deviceID) ?? true
            )
        }
        return metadata
    }

    private nonisolated static func inputCapableDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0, nil,
            &size
        ) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0, nil,
            &size,
            &ids
        ) == noErr else {
            return []
        }
        return ids.filter { hasInputStreams($0) }
    }

    private nonisolated static func hasInputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr else {
            return false
        }
        return size > 0
    }

    private nonisolated static func transportType(for deviceID: AudioDeviceID) -> UInt32? {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport) == noErr else {
            return nil
        }
        return transport
    }

    private nonisolated static func isDeviceAlive(for deviceID: AudioDeviceID) -> Bool? {
        var isAlive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &isAlive) == noErr else {
            return nil
        }
        return isAlive != 0
    }

    private nonisolated static func deviceUID(for deviceID: AudioDeviceID) -> String? {
        var cfUID: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafeMutablePointer(to: &cfUID) { ptr in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let cfUID else { return nil }
        return cfUID as String
    }
}
