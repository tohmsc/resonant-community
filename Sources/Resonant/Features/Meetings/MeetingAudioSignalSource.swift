import CoreAudio
import Foundation
import os

protocol MeetingAudioSignalSource: Sendable {
    var signals: AsyncStream<Bool> { get }
    func currentValue() -> Bool
    var activeProcessBundleIDSignals: AsyncStream<[String]> { get }
    func currentActiveProcessBundleIDs() -> [String]
    var activeOutputProcessBundleIDSignals: AsyncStream<[String]> { get }
    func currentActiveOutputProcessBundleIDs() -> [String]
    var supportsPerProcessAudioInspection: Bool { get }
    func lastDeviceTopologyChangeAt() -> Date?
}

extension MeetingAudioSignalSource {
    var activeProcessBundleIDSignals: AsyncStream<[String]> {
        AsyncStream { $0.finish() }
    }

    func currentActiveProcessBundleIDs() -> [String] {
        []
    }

    var activeOutputProcessBundleIDSignals: AsyncStream<[String]> {
        AsyncStream { $0.finish() }
    }

    func currentActiveOutputProcessBundleIDs() -> [String] {
        []
    }

    var supportsPerProcessAudioInspection: Bool {
        false
    }

    func lastDeviceTopologyChangeAt() -> Date? {
        nil
    }
}

/// Observes whether any physical input device is currently running.
/// This reads CoreAudio device state only; it does not capture audio samples.
final class CoreAudioMeetingAudioSignalSource: MeetingAudioSignalSource, @unchecked Sendable {

    struct RunningInputDeviceInfo: Equatable, Sendable {
        let uid: String
        let name: String?
        let transportType: UInt32?
    }

    /// Identifies `listenerQueue` so `deinit` can detect when it is already
    /// executing on that queue and avoid a re-entrant `sync` (libdispatch traps
    /// on `dispatch_sync` called on a queue already owned by the current thread).
    private static let queueKey = DispatchSpecificKey<ObjectIdentifier>()

    private let listenerQueue = DispatchQueue(label: "com.resonance.resonant.meeting-audio-signal")
    private let log = Logger.resonant("MeetingAudioSignal")
    private var deviceIDs: [AudioDeviceID] = []
    private var continuation: AsyncStream<Bool>.Continuation?
    private var runningUIDsContinuation: AsyncStream<[String]>.Continuation?
    private var activeProcessBundleIDsContinuation: AsyncStream<[String]>.Continuation?
    private var activeOutputProcessBundleIDsContinuation: AsyncStream<[String]>.Continuation?
    private var lastEmittedValue = false
    private var systemDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var runningListenerBlocks: [AudioDeviceID: AudioObjectPropertyListenerBlock] = [:]
    private var lastEmittedRunningUIDs: [String] = []
    private var lastEmittedActiveProcessBundleIDs: [String] = []
    private var lastEmittedActiveOutputProcessBundleIDs: [String] = []
    private var lastTopologyChangeAt: Date?
    private var isObservingProcessList = false
    private var pollTimer: DispatchSourceTimer?

    let signals: AsyncStream<Bool>
    let runningInputDeviceUIDSignals: AsyncStream<[String]>
    let activeProcessBundleIDSignals: AsyncStream<[String]>
    let activeOutputProcessBundleIDSignals: AsyncStream<[String]>

    var supportsPerProcessAudioInspection: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    init() {
        var stream: AsyncStream<Bool>!
        var capturedContinuation: AsyncStream<Bool>.Continuation!

        stream = AsyncStream<Bool>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            capturedContinuation = continuation
        }

        var uidsStream: AsyncStream<[String]>!
        var capturedUIDsContinuation: AsyncStream<[String]>.Continuation!

        uidsStream = AsyncStream<[String]>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            capturedUIDsContinuation = continuation
        }

        var processStream: AsyncStream<[String]>!
        var capturedProcessContinuation: AsyncStream<[String]>.Continuation!

        processStream = AsyncStream<[String]>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            capturedProcessContinuation = continuation
        }

        var outputProcessStream: AsyncStream<[String]>!
        var capturedOutputProcessContinuation: AsyncStream<[String]>.Continuation!

        outputProcessStream = AsyncStream<[String]>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            capturedOutputProcessContinuation = continuation
        }

        signals = stream
        runningInputDeviceUIDSignals = uidsStream
        activeProcessBundleIDSignals = processStream
        activeOutputProcessBundleIDSignals = outputProcessStream
        continuation = capturedContinuation
        runningUIDsContinuation = capturedUIDsContinuation
        activeProcessBundleIDsContinuation = capturedProcessContinuation
        activeOutputProcessBundleIDsContinuation = capturedOutputProcessContinuation

        listenerQueue.setSpecific(key: Self.queueKey, value: ObjectIdentifier(self))

        listenerQueue.async { [weak self] in
            guard let self else { return }
            self.installSystemDeviceListener()
            self.installProcessListListener()
            self.refreshObservedDevices(emitIfChanged: false)
            self.startPollingFallback()
        }
    }

    deinit {
        // `deinit` can be reached from a `[weak self]` block already running on
        // `listenerQueue` (e.g. the poll timer dropping the last strong ref). In
        // that case `listenerQueue.sync` would re-enter the queue we already own
        // and trap, so run the teardown inline; otherwise serialize as usual.
        if DispatchQueue.getSpecific(key: Self.queueKey) == ObjectIdentifier(self) {
            tearDown()
        } else {
            listenerQueue.sync { tearDown() }
        }
    }

    private func tearDown() {
        pollTimer?.cancel()
        pollTimer = nil
        removeProcessListListener()
        removeSystemDeviceListener()
        removeRunningListeners(for: deviceIDs)
        deviceIDs.removeAll()
        continuation?.finish()
        continuation = nil
        runningUIDsContinuation?.finish()
        runningUIDsContinuation = nil
        activeProcessBundleIDsContinuation?.finish()
        activeProcessBundleIDsContinuation = nil
        activeOutputProcessBundleIDsContinuation?.finish()
        activeOutputProcessBundleIDsContinuation = nil
    }

    func currentValue() -> Bool {
        listenerQueue.sync {
            lastEmittedValue
        }
    }

    func currentRunningInputDeviceUIDs() -> [String] {
        listenerQueue.sync {
            refreshObservedDevices(emitIfChanged: true)
            return lastEmittedRunningUIDs
        }
    }

    func currentActiveProcessBundleIDs() -> [String] {
        listenerQueue.sync {
            lastEmittedActiveProcessBundleIDs
        }
    }

    func currentActiveOutputProcessBundleIDs() -> [String] {
        listenerQueue.sync {
            lastEmittedActiveOutputProcessBundleIDs
        }
    }

    func lastDeviceTopologyChangeAt() -> Date? {
        listenerQueue.sync {
            lastTopologyChangeAt
        }
    }

    private static let listenerCallback: AudioObjectPropertyListenerProc = {
        _, numberAddresses, addresses, clientData in
        guard let clientData else { return kAudioHardwareNoError }
        let source = Unmanaged<CoreAudioMeetingAudioSignalSource>.fromOpaque(clientData).takeUnretainedValue()
        let changedSelectors = (0..<Int(numberAddresses)).map { addresses[$0].mSelector }
        if changedSelectors.contains(kAudioHardwarePropertyDevices) {
            source.refreshDevicesAndEmit()
        } else {
            source.checkAndEmit()
        }
        return kAudioHardwareNoError
    }

    private func refreshDevicesAndEmit() {
        listenerQueue.async { [weak self] in
            self?.refreshObservedDevices(emitIfChanged: true)
        }
    }

    private func checkAndEmit() {
        listenerQueue.async { [weak self] in
            self?.checkRunningStateAndEmit()
        }
    }

    private func checkRunningStateAndEmit() {
        let anyRunning = deviceIDs.contains { Self.isDeviceRunning($0) }
        if anyRunning != lastEmittedValue {
            lastEmittedValue = anyRunning
            continuation?.yield(anyRunning)
        }
        let runningUIDs = Self.runningInputDeviceUIDs(from: deviceIDs)
        if runningUIDs != lastEmittedRunningUIDs {
            lastEmittedRunningUIDs = runningUIDs
            runningUIDsContinuation?.yield(runningUIDs)
        }
        refreshActiveProcessBundleIDs(emitIfChanged: true)
    }

    private func refreshActiveProcessBundleIDs(emitIfChanged: Bool) {
        let active = Self.activeProcessBundleIDs()
        if emitIfChanged {
            if active.input != lastEmittedActiveProcessBundleIDs {
                lastEmittedActiveProcessBundleIDs = active.input
                activeProcessBundleIDsContinuation?.yield(active.input)
            }
            if active.output != lastEmittedActiveOutputProcessBundleIDs {
                lastEmittedActiveOutputProcessBundleIDs = active.output
                activeOutputProcessBundleIDsContinuation?.yield(active.output)
            }
        } else {
            lastEmittedActiveProcessBundleIDs = active.input
            lastEmittedActiveOutputProcessBundleIDs = active.output
        }
    }

    private func refreshObservedDevices(emitIfChanged: Bool) {
        let refreshedDeviceIDs = Self.physicalInputDeviceIDs()
        let oldSet = Set(deviceIDs)
        let newSet = Set(refreshedDeviceIDs)

        let removed = deviceIDs.filter { !newSet.contains($0) }
        let added = refreshedDeviceIDs.filter { !oldSet.contains($0) }

        if emitIfChanged && (!added.isEmpty || !removed.isEmpty) {
            lastTopologyChangeAt = Date()
        }

        removeRunningListeners(for: removed)
        addRunningListeners(for: added)
        deviceIDs = refreshedDeviceIDs

        let anyRunning = deviceIDs.contains { Self.isDeviceRunning($0) }
        let runningUIDs = Self.runningInputDeviceUIDs(from: deviceIDs)
        if emitIfChanged {
            if anyRunning != lastEmittedValue {
                lastEmittedValue = anyRunning
                continuation?.yield(anyRunning)
            }
            if runningUIDs != lastEmittedRunningUIDs {
                lastEmittedRunningUIDs = runningUIDs
                runningUIDsContinuation?.yield(runningUIDs)
            }
        } else {
            lastEmittedValue = anyRunning
            lastEmittedRunningUIDs = runningUIDs
        }
        refreshActiveProcessBundleIDs(emitIfChanged: emitIfChanged)
    }

    private func startPollingFallback() {
        guard pollTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: listenerQueue)
        timer.schedule(deadline: .now() + .seconds(30), repeating: .seconds(30), leeway: .seconds(5))
        timer.setEventHandler { [weak self] in
            self?.refreshObservedDevices(emitIfChanged: true)
        }
        pollTimer = timer
        timer.resume()
    }

    private func installSystemDeviceListener() {
        guard systemDeviceListenerBlock == nil else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refreshObservedDevices(emitIfChanged: true)
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            listenerQueue,
            block
        )
        if status == noErr {
            systemDeviceListenerBlock = block
        } else {
            log.warning("system_device_listener_add_failed status=\(status)")
        }
    }

    private func removeSystemDeviceListener() {
        guard let block = systemDeviceListenerBlock else { return }
        systemDeviceListenerBlock = nil
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            listenerQueue,
            block
        )
    }

    private func installProcessListListener() {
        guard #available(macOS 14.2, *), !isObservingProcessList else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = AudioObjectAddPropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            Self.listenerCallback,
            selfPtr
        )
        if status == noErr {
            isObservingProcessList = true
        } else {
            log.warning("process_list_listener_add_failed status=\(status)")
        }
    }

    private func removeProcessListListener() {
        guard #available(macOS 14.2, *), isObservingProcessList else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        AudioObjectRemovePropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            Self.listenerCallback,
            selfPtr
        )
        isObservingProcessList = false
    }

    private func addRunningListeners(for deviceIDs: [AudioDeviceID]) {
        for deviceID in deviceIDs where runningListenerBlocks[deviceID] == nil {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.checkRunningStateAndEmit()
            }
            let status = AudioObjectAddPropertyListenerBlock(deviceID, &address, listenerQueue, block)
            if status == noErr {
                runningListenerBlocks[deviceID] = block
            } else {
                log.warning("running_listener_add_failed device=\(deviceID) status=\(status)")
            }
        }
    }

    private func removeRunningListeners(for deviceIDs: [AudioDeviceID]) {
        for deviceID in deviceIDs {
            guard let block = runningListenerBlocks.removeValue(forKey: deviceID) else { continue }
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(deviceID, &address, listenerQueue, block)
        }
    }

    private static func physicalInputDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return []
        }

        return deviceIDs.filter { deviceID in
            var inputAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var inputSize: UInt32 = 0
            let status = AudioObjectGetPropertyDataSize(deviceID, &inputAddress, 0, nil, &inputSize)
            return status == noErr && inputSize > 0
        }
    }

    nonisolated static func runningInputDeviceUIDs() -> [String] {
        runningInputDeviceUIDs(from: physicalInputDeviceIDs())
    }

    nonisolated static func filterRunningInputDeviceUIDs(_ devices: [RunningInputDeviceInfo]) -> [String] {
        let valid = devices.filter { !$0.uid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !valid.isEmpty else { return [] }

        let physical = valid.filter {
            !isVirtualOrAggregateInput(uid: $0.uid, name: $0.name, transportType: $0.transportType)
        }
        let chosen = physical.isEmpty ? valid : physical
        return Array(Set(chosen.map(\.uid))).sorted()
    }

    nonisolated static func isVirtualOrAggregateInput(
        uid: String,
        name: String?,
        transportType: UInt32?
    ) -> Bool {
        if let transportType,
           transportType == kAudioDeviceTransportTypeVirtual
            || transportType == kAudioDeviceTransportTypeAggregate {
            return true
        }

        let loweredUID = uid.lowercased()
        if loweredUID.hasPrefix("cadefaultdeviceaggregate")
            || loweredUID.contains("blackhole")
            || loweredUID.contains("soundflower")
            || loweredUID.contains("loopback")
            || loweredUID.contains("vb-cable")
            || loweredUID.contains("vbcable") {
            return true
        }

        if let loweredName = name?.lowercased() {
            if loweredName.contains("blackhole")
                || loweredName.contains("soundflower")
                || loweredName.contains("loopback")
                || loweredName.contains("vb-cable")
                || loweredName.contains("cadefaultdeviceaggregate")
                || loweredName.contains("aggregate device")
                || loweredName.contains("multi-output") {
                return true
            }
        }

        return false
    }

    private nonisolated static func runningInputDeviceUIDs(from deviceIDs: [AudioDeviceID]) -> [String] {
        let runningInfos: [RunningInputDeviceInfo] = deviceIDs.compactMap { deviceID in
            guard isDeviceRunning(deviceID), let uid = deviceUID(for: deviceID) else {
                return nil
            }
            return RunningInputDeviceInfo(
                uid: uid,
                name: deviceName(for: deviceID),
                transportType: transportType(for: deviceID)
            )
        }
        return filterRunningInputDeviceUIDs(runningInfos)
    }

    private nonisolated static func deviceUID(for deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfValue: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &cfValue) { ptr in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let cfValue else { return nil }
        return cfValue.takeRetainedValue() as String
    }

    private nonisolated static func deviceName(for deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfValue: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &cfValue) { ptr in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let cfValue else { return nil }
        return cfValue.takeRetainedValue() as String
    }

    private nonisolated static func transportType(for deviceID: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport)
        return status == noErr ? transport : nil
    }

    private static func isDeviceRunning(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var isRunning: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &isRunning)
        return status == noErr && isRunning != 0
    }

    /// Reads CoreAudio's per-process input status (macOS 14.2+, zero permissions, no audio capture)
    /// and returns sorted bundle identifiers of other processes currently capturing from a microphone.
    nonisolated static func activeInputProcessBundleIDs(
        excludingOwnPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        excludingOwnBundleID: String? = Bundle.main.bundleIdentifier
    ) -> [String] {
        activeProcessBundleIDs(
            excludingOwnPID: excludingOwnPID,
            excludingOwnBundleID: excludingOwnBundleID
        ).input
    }

    /// Reads CoreAudio's per-process output status (macOS 14.2+, zero permissions, no audio capture)
    /// and returns sorted bundle identifiers of other processes currently playing audio.
    nonisolated static func activeOutputProcessBundleIDs(
        excludingOwnPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        excludingOwnBundleID: String? = Bundle.main.bundleIdentifier
    ) -> [String] {
        activeProcessBundleIDs(
            excludingOwnPID: excludingOwnPID,
            excludingOwnBundleID: excludingOwnBundleID
        ).output
    }

    nonisolated static func activeProcessBundleIDs(
        excludingOwnPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        excludingOwnBundleID: String? = Bundle.main.bundleIdentifier
    ) -> (input: [String], output: [String]) {
        guard #available(macOS 14.2, *) else { return ([], []) }
        var listAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &listAddress,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return ([], [])
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var processIDs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &listAddress,
            0,
            nil,
            &dataSize,
            &processIDs
        ) == noErr else {
            return ([], [])
        }

        let excludedBundle = excludingOwnBundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var inputResults: Set<String> = []
        var outputResults: Set<String> = []
        let actualCount = min(count, Int(dataSize) / MemoryLayout<AudioObjectID>.size)

        for index in 0..<actualCount {
            let objectID = processIDs[index]
            let isInput = processIsRunningInput(objectID)
            let isOutput = processIsRunningOutput(objectID)
            guard isInput || isOutput else { continue }
            if let pid = processPID(objectID), pid == excludingOwnPID {
                continue
            }
            guard let bundleID = processBundleID(objectID)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !bundleID.isEmpty
            else {
                continue
            }
            let lowered = bundleID.lowercased()
            if let excludedBundle, lowered == excludedBundle {
                continue
            }
            if lowered == "com.resonance.resonant" || lowered.hasPrefix("com.resonance.") {
                continue
            }
            if isInput { inputResults.insert(bundleID) }
            if isOutput { outputResults.insert(bundleID) }
        }

        return (inputResults.sorted(), outputResults.sorted())
    }

    @available(macOS 14.2, *)
    private nonisolated static func processIsRunningInput(_ objectID: AudioObjectID) -> Bool {
        processIsRunning(objectID, selector: kAudioProcessPropertyIsRunningInput)
    }

    @available(macOS 14.2, *)
    private nonisolated static func processIsRunningOutput(_ objectID: AudioObjectID) -> Bool {
        processIsRunning(objectID, selector: kAudioProcessPropertyIsRunningOutput)
    }

    @available(macOS 14.2, *)
    private nonisolated static func processIsRunning(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &running) == noErr && running != 0
    }

    @available(macOS 14.2, *)
    private nonisolated static func processPID(_ objectID: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &pid) == noErr else {
            return nil
        }
        return pid
    }

    @available(macOS 14.2, *)
    private nonisolated static func processBundleID(_ objectID: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfValue: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &cfValue) { ptr in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let cfValue else { return nil }
        return cfValue.takeRetainedValue() as String
    }
}
