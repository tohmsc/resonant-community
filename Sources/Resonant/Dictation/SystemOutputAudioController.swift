import AudioToolbox
import CoreAudio
import Foundation

@MainActor
final class SystemOutputAudioController {

    private enum Error: Swift.Error {
        case unsupportedOS
    }

    private struct AttenuatedState {
        let deviceID: AudioDeviceID
        let originalVolume: Float32
        let generation: Int
    }

    nonisolated private static let duckedVolume: Float32 = 0.15

    private let defaultOutputDeviceIDProvider: () throws -> AudioDeviceID
    private let getVolume: (AudioDeviceID) -> Float32?
    private let setVolume: (AudioDeviceID, Float32) -> Bool
    private let workQueue = DispatchQueue(label: "com.resonance.resonant.system-output-audio")
    private var attenuatedState: AttenuatedState?
    private var duckingGeneration = 0
    private var duckingInFlight = false
    private var duckingRequested = false
    private var pendingDuckTask: Task<Void, Never>?
    private var activeDuckWorkCount = 0
    private var pendingRestoreWorkCount = 0
    private var pendingRestoreCallbacks: [@MainActor @Sendable () -> Void] = []

    init() {
        self.defaultOutputDeviceIDProvider = Self.defaultOutputDeviceID
        self.getVolume = Self.outputVolume
        self.setVolume = Self.setOutputVolume
    }

    init(
        defaultOutputDeviceIDProvider: @escaping () throws -> AudioDeviceID,
        getVolume: @escaping (AudioDeviceID) -> Float32?,
        setVolume: @escaping (AudioDeviceID, Float32) -> Bool
    ) {
        self.defaultOutputDeviceIDProvider = defaultOutputDeviceIDProvider
        self.getVolume = getVolume
        self.setVolume = setVolume
    }

    func beginDuckingIfNeeded(enabled: Bool, delay: Duration = .zero) {
        guard enabled else { return }
        duckingRequested = true
        flushPendingRestoreCallbacks()
        guard attenuatedState == nil, !duckingInFlight else { return }
        pendingDuckTask?.cancel()
        pendingDuckTask = nil
        duckingGeneration += 1
        let generation = duckingGeneration
        if delay > .zero {
            pendingDuckTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard let self,
                      self.duckingRequested,
                      self.duckingGeneration == generation,
                      self.attenuatedState == nil,
                      !self.duckingInFlight else { return }
                self.pendingDuckTask = nil
                self.startDuckingWork(generation: generation)
            }
            return
        }
        startDuckingWork(generation: generation)
    }

    private func startDuckingWork(generation: Int) {
        duckingInFlight = true
        activeDuckWorkCount += 1
        let defaultOutputDeviceIDProvider = self.defaultOutputDeviceIDProvider
        let getVolume = self.getVolume
        let setVolume = self.setVolume

        workQueue.async {
            guard let deviceID = try? defaultOutputDeviceIDProvider(),
                  let originalVolume = getVolume(deviceID)
            else {
                Task { @MainActor in
                    self.finishDuckingAttempt(generation: generation)
                }
                return
            }

            let targetVolume = min(originalVolume, Self.duckedVolume)
            guard targetVolume < originalVolume else {
                Task { @MainActor in
                    self.finishDuckingAttempt(generation: generation)
                }
                return
            }
            guard setVolume(deviceID, targetVolume) else {
                Task { @MainActor in
                    self.finishDuckingAttempt(generation: generation)
                }
                return
            }

            Task { @MainActor in
                self.finishAppliedDuckingAttempt(
                    generation: generation,
                    deviceID: deviceID,
                    originalVolume: originalVolume,
                    setVolume: setVolume
                )
            }
        }
    }

    func endDuckingIfNeeded(onRestored: (@MainActor @Sendable () -> Void)? = nil) {
        duckingRequested = false
        duckingGeneration += 1
        duckingInFlight = false
        pendingDuckTask?.cancel()
        pendingDuckTask = nil
        if let onRestored {
            pendingRestoreCallbacks.append(onRestored)
        }
        guard let attenuatedState else {
            if activeDuckWorkCount == 0 && pendingRestoreWorkCount == 0 {
                flushPendingRestoreCallbacks()
            }
            return
        }
        self.attenuatedState = nil
        restoreVolume(
            deviceID: attenuatedState.deviceID,
            volume: attenuatedState.originalVolume,
            setVolume: self.setVolume
        )
    }

    private func finishAppliedDuckingAttempt(
        generation: Int,
        deviceID: AudioDeviceID,
        originalVolume: Float32,
        setVolume: @escaping (AudioDeviceID, Float32) -> Bool
    ) {
        activeDuckWorkCount = max(0, activeDuckWorkCount - 1)
        if duckingGeneration == generation {
            duckingInFlight = false
        }

        guard duckingRequested else {
            restoreVolume(deviceID: deviceID, volume: originalVolume, setVolume: setVolume)
            return
        }

        guard let currentState = attenuatedState else {
            attenuatedState = AttenuatedState(
                deviceID: deviceID,
                originalVolume: originalVolume,
                generation: generation
            )
            return
        }

        guard currentState.deviceID != deviceID else { return }
        guard generation >= currentState.generation else {
            restoreVolume(deviceID: deviceID, volume: originalVolume, setVolume: setVolume)
            return
        }

        attenuatedState = AttenuatedState(
            deviceID: deviceID,
            originalVolume: originalVolume,
            generation: generation
        )
        restoreVolume(
            deviceID: currentState.deviceID,
            volume: currentState.originalVolume,
            setVolume: setVolume
        )
    }

    private func finishDuckingAttempt(generation: Int) {
        activeDuckWorkCount = max(0, activeDuckWorkCount - 1)
        if duckingGeneration == generation {
            duckingInFlight = false
        }
        if activeDuckWorkCount == 0 && pendingRestoreWorkCount == 0 && !duckingRequested {
            flushPendingRestoreCallbacks()
        }
    }

    private func restoreVolume(
        deviceID: AudioDeviceID,
        volume: Float32,
        setVolume: @escaping (AudioDeviceID, Float32) -> Bool
    ) {
        pendingRestoreWorkCount += 1
        workQueue.async {
            _ = setVolume(deviceID, volume)
            Task { @MainActor in
                self.finishRestoreWork()
            }
        }
    }

    private func finishRestoreWork() {
        pendingRestoreWorkCount = max(0, pendingRestoreWorkCount - 1)
        if activeDuckWorkCount == 0 && pendingRestoreWorkCount == 0 && !duckingRequested {
            flushPendingRestoreCallbacks()
        }
    }

    private func flushPendingRestoreCallbacks() {
        guard !pendingRestoreCallbacks.isEmpty else { return }
        let callbacks = pendingRestoreCallbacks
        pendingRestoreCallbacks.removeAll()
        for callback in callbacks {
            callback()
        }
    }

    private static func defaultOutputDeviceID() throws -> AudioDeviceID {
        guard #available(macOS 14.2, *) else {
            throw Error.unsupportedOS
        }
        return try SystemAudioCapture.defaultOutputDeviceID()
    }

    private static func outputVolume(deviceID: AudioDeviceID) -> Float32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }

        var volume: Float32 = 0
        var dataSize = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &dataSize,
            &volume
        )
        guard status == noErr else { return nil }
        return volume
    }

    private static func setOutputVolume(deviceID: AudioDeviceID, volume: Float32) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return false }

        var clampedVolume = min(max(volume, 0), 1)
        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<Float32>.size),
            &clampedVolume
        )
        return status == noErr
    }
}
