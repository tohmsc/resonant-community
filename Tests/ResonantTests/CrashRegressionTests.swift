import ApplicationServices
import CoreML
import os
import XCTest
@testable import Resonant

/// Pins the fixes for crash groups reported in Sentry (`apple-ios`). Each test
/// feeds the input that used to trap.
final class CrashRegressionTests: XCTestCase {
    // MARK: - APPLE-IOS-HA / TH: non-finite AX geometry

    func testFrameBucketMatchesPreviousFormulaForOrdinaryGeometry() {
        let position = CGPoint(x: 812, y: 455)
        let size = CGSize(width: 640, height: 38)
        let previous = [
            Int((position.x / 80).rounded()),
            Int((position.y / 80).rounded()),
            Int((size.width / 80).rounded()),
            Int((size.height / 40).rounded()),
        ].map(String.init).joined(separator: ":")

        XCTAssertEqual(AXGeometry.frameBucket(position: position, size: size), previous)
        // Off-screen-left element on a secondary display; -0.5 rounds away from zero.
        XCTAssertEqual(
            AXGeometry.frameBucket(position: CGPoint(x: -1_710, y: -40), size: CGSize(width: 0, height: 0)),
            "-21:-1:0:0"
        )
    }

    func testFrameBucketRejectsValuesThatUsedToTrap() {
        let size = CGSize(width: 640, height: 38)
        XCTAssertNil(AXGeometry.frameBucket(position: CGPoint(x: CGFloat.nan, y: 10), size: size))
        XCTAssertNil(AXGeometry.frameBucket(position: CGPoint(x: 10, y: CGFloat.infinity), size: size))
        XCTAssertNil(AXGeometry.frameBucket(position: .zero, size: CGSize(width: -CGFloat.infinity, height: 1)))
        XCTAssertNil(AXGeometry.frameBucket(position: .zero, size: CGSize(width: 1, height: CGFloat.nan)))
        XCTAssertNil(AXGeometry.frameBucket(position: CGPoint(x: 1e30, y: 0), size: size))
    }

    func testRoundedIntIsNilWhereIntWouldTrap() {
        XCTAssertEqual(AXGeometry.roundedInt(12.5), 13)
        XCTAssertEqual(AXGeometry.roundedInt(-0.4), 0)
        XCTAssertNil(AXGeometry.roundedInt(.nan))
        XCTAssertNil(AXGeometry.roundedInt(.infinity))
        XCTAssertNil(AXGeometry.roundedInt(CGFloat(Double(Int.max) * 2)))
    }

    func testAXValueDecodingDropsNonFiniteGeometry() {
        var nanPoint = CGPoint(x: CGFloat.nan, y: 4)
        var point = CGPoint(x: 3, y: 4)
        var infiniteSize = CGSize(width: 5, height: CGFloat.infinity)
        var size = CGSize(width: 5, height: 6)

        XCTAssertNil(AXGeometry.point(from: AXValueCreate(.cgPoint, &nanPoint)))
        XCTAssertEqual(AXGeometry.point(from: AXValueCreate(.cgPoint, &point)), point)
        XCTAssertNil(AXGeometry.size(from: AXValueCreate(.cgSize, &infiniteSize)))
        XCTAssertEqual(AXGeometry.size(from: AXValueCreate(.cgSize, &size)), size)

        // A value of the wrong AX type, or no AXValue at all, is not geometry.
        XCTAssertNil(AXGeometry.point(from: AXValueCreate(.cgSize, &size)))
        XCTAssertNil(AXGeometry.size(from: "not geometry" as NSString))
        XCTAssertNil(AXGeometry.point(from: nil))
    }

    // MARK: - APPLE-IOS-YN / Y9: AX walks into our own process

    func testTreeWalkNeverVisitsOwnProcess() {
        let ownApplication = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        var visited = 0

        ContextExtractor.walkTree(element: ownApplication, depth: 0, maxDepth: 4) { _ in
            visited += 1
            return true
        }

        XCTAssertEqual(visited, 0)
        XCTAssertTrue(ContextExtractor.isOwnProcess(ProcessInfo.processInfo.processIdentifier))
        XCTAssertFalse(ContextExtractor.isOwnProcess(1))
    }

    // MARK: - APPLE-IOS-YH: system-defined event payloads

    func testSystemDefinedKeyDataKeepsLowBitsOfWideData1() {
        // Fn/Globe key-down packed in the low 32 bits, with high bits set:
        // `Int32(data1)` trapped on this.
        let data1 = Int(bitPattern: 0x0000_0001_00B3_0A00)
        let rawData = HotkeyManager.systemDefinedKeyData(data1)

        XCTAssertEqual(rawData, 0x00B3_0A00)
        XCTAssertEqual(UInt16((rawData & 0xFFFF_0000) >> 16), 0xB3)
        XCTAssertEqual(UInt8((rawData & 0x0000_FF00) >> 8), 0x0A)
    }

    func testSystemDefinedKeyDataMatchesPreviousDecodingInInt32Range() {
        for data1 in [0, 0x00B3_0A00, 0x003F_0B00, -1, Int(Int32.min), Int(Int32.max)] {
            XCTAssertEqual(
                HotkeyManager.systemDefinedKeyData(data1),
                UInt32(bitPattern: Int32(data1)),
                "data1 \(data1)"
            )
        }
    }

    func testEventKeyCodeOutsideUInt16MatchesNoKey() {
        XCTAssertEqual(HotkeyManager.eventKeyCode(49), 49)
        XCTAssertEqual(HotkeyManager.eventKeyCode(63), 63)
        XCTAssertEqual(HotkeyManager.eventKeyCode(-1), .max)
        XCTAssertEqual(HotkeyManager.eventKeyCode(70_000), .max)
    }

    // MARK: - APPLE-IOS-J6: Qwen3 on macOS 27

    @available(macOS 15, *)
    func testQwen3StaysOffTheGPUOnMacOS27() {
        func units(_ major: Int) -> MLComputeUnits {
            Qwen3AsrModels.defaultComputeUnits(
                operatingSystemVersion: OperatingSystemVersion(majorVersion: major, minorVersion: 0, patchVersion: 1)
            )
        }

        XCTAssertEqual(units(15), .all)
        XCTAssertEqual(units(26), .all)
        XCTAssertEqual(units(27), .cpuAndNeuralEngine)
        XCTAssertEqual(units(28), .cpuAndNeuralEngine)
    }

    @available(macOS 15, *)
    func testQwen3ComputeUnitsFallbackChainStaysOffGPUOnMacOS27() {
        let macOS26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 3, patchVersion: 1)
        let macOS27 = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 1)

        XCTAssertEqual(
            Qwen3AsrModels.computeUnitsFallbackChain(startingWith: .cpuAndNeuralEngine, operatingSystemVersion: macOS27),
            [.cpuAndNeuralEngine, .cpuOnly]
        )
        XCTAssertEqual(
            Qwen3AsrModels.computeUnitsFallbackChain(startingWith: .all, operatingSystemVersion: macOS27),
            [.cpuAndNeuralEngine, .cpuOnly]
        )
        XCTAssertEqual(
            Qwen3AsrModels.computeUnitsFallbackChain(startingWith: .cpuAndGPU, operatingSystemVersion: macOS27),
            [.cpuAndNeuralEngine, .cpuOnly]
        )
        XCTAssertEqual(
            Qwen3AsrModels.computeUnitsFallbackChain(startingWith: .all, operatingSystemVersion: macOS26),
            [.all, .cpuOnly]
        )
        XCTAssertEqual(
            Qwen3AsrModels.computeUnitsFallbackChain(startingWith: .cpuOnly, operatingSystemVersion: macOS27),
            [.cpuOnly]
        )
    }

    @available(macOS 15, *)
    func testQwen3FallsBackToCPUOnlyWhenANEPlanFailsWithErrorMinus14() async throws {
        var attemptedUnits: [MLComputeUnits] = []
        let planError = NSError(
            domain: "com.apple.CoreML",
            code: 0,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Failed to build the model execution plan using a model architecture file qwen3_asr_decoder_stateful.mlmodelc/model.mil with error code: -14."
            ]
        )

        let loaded = try await Qwen3AsrModels.loadWithComputeUnitsFallback(
            named: "qwen3_asr_decoder_stateful",
            primaryComputeUnits: .cpuAndNeuralEngine
        ) { config in
            attemptedUnits.append(config.computeUnits)
            if config.computeUnits == .cpuAndNeuralEngine {
                throw planError
            }
            return "cpu-fallback-ok"
        }

        XCTAssertEqual(loaded, "cpu-fallback-ok")
        XCTAssertEqual(attemptedUnits, [.cpuAndNeuralEngine, .cpuOnly])
    }

    @available(macOS 15, *)
    func testQwen3DoesNotRetryOnCancellationError() async {
        var attemptedUnits: [MLComputeUnits] = []

        do {
            let _: String = try await Qwen3AsrModels.loadWithComputeUnitsFallback(
                named: "qwen3_asr_decoder_stateful",
                primaryComputeUnits: .cpuAndNeuralEngine
            ) { config in
                attemptedUnits.append(config.computeUnits)
                throw CancellationError()
            }
            XCTFail("Expected CancellationError to propagate")
        } catch is CancellationError {
            XCTAssertEqual(attemptedUnits, [.cpuAndNeuralEngine])
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    @available(macOS 15, *)
    func testQwen3RejectsResultWhenTaskCancelledDuringLoad() async {
        let task = Task<String, Error> {
            try await Qwen3AsrModels.loadWithComputeUnitsFallback(
                named: "qwen3_asr_decoder_stateful",
                primaryComputeUnits: .cpuAndNeuralEngine
            ) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return "ignored-cancellation-result"
            }
        }

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError when task is cancelled during loader")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    @available(macOS 15, *)
    func testQwen3ThrowsFinalErrorWhenBothPrimaryAndCPUFallbackFail() async {
        var attemptedUnits: [MLComputeUnits] = []
        let primaryError = NSError(domain: "com.apple.CoreML", code: -14)
        let cpuError = NSError(domain: "com.apple.CoreML", code: -1)

        do {
            let _: String = try await Qwen3AsrModels.loadWithComputeUnitsFallback(
                named: "qwen3_asr_decoder_stateful",
                primaryComputeUnits: .cpuAndNeuralEngine
            ) { config in
                attemptedUnits.append(config.computeUnits)
                throw config.computeUnits == .cpuAndNeuralEngine ? primaryError : cpuError
            }
            XCTFail("Expected load error to propagate")
        } catch let error as NSError {
            XCTAssertEqual(attemptedUnits, [.cpuAndNeuralEngine, .cpuOnly])
            XCTAssertEqual(error.code, -1)
        }
    }

    func testCoreAudioMeetingAudioSignalSourceLifecycleStressDoesNotDeadlockOrCrash() {
        for _ in 0..<10 {
            let source = CoreAudioMeetingAudioSignalSource()
            _ = source.currentValue()
        }
    }

    @MainActor
    func testBrowserURLChangeObserverDeallocatesCleanlyAfterStartStop() async {
        weak var weakObserver: BrowserURLChangeObserver?
        do {
            let observer = BrowserURLChangeObserver()
            weakObserver = observer
            observer.start()
            await Task.yield()
            observer.stop()
        }
        await Task.yield()
        XCTAssertNil(weakObserver)
    }

    @MainActor
    func testBrowserURLChangeObserverOffMainDeinitRetainsContextUntilMainSourceRemoved() async throws {
        struct Subject {
            let box: OSAllocatedUnfairLock<BrowserURLChangeObserver?>
            weak var observer: BrowserURLChangeObserver?
            weak var context: AnyObject?
            let source: CFRunLoopSource
        }

        @MainActor
        func makeSubject() throws -> Subject {
            let observer = BrowserURLChangeObserver()
            let installed = try XCTUnwrap(observer.installEntryForTesting(pid: getpid()))
            return Subject(
                box: OSAllocatedUnfairLock(initialState: observer),
                observer: observer,
                context: installed.context,
                source: installed.source
            )
        }

        let subject = try makeSubject()
        XCTAssertTrue(CFRunLoopContainsSource(CFRunLoopGetMain(), subject.source, .defaultMode))

        let deinitDone = DispatchSemaphore(value: 0)
        let box = subject.box
        let ranOffMain = OSAllocatedUnfairLock(initialState: false)
        DispatchQueue.global(qos: .userInitiated).async {
            ranOffMain.withLock { $0 = !Thread.isMainThread }
            box.withLock { $0 = nil }
            deinitDone.signal()
        }

        XCTAssertEqual(deinitDone.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(ranOffMain.withLock { $0 })
        XCTAssertNil(subject.observer)
        XCTAssertTrue(CFRunLoopContainsSource(CFRunLoopGetMain(), subject.source, .defaultMode))

        BrowserURLChangeObserver.drainRegistrationQueueForTesting()
        XCTAssertNotNil(subject.context)

        let mainDetached = expectation(description: "main queue detached AXObserver run loop source")
        DispatchQueue.main.async {
            mainDetached.fulfill()
        }
        await fulfillment(of: [mainDetached], timeout: 5)

        XCTAssertFalse(CFRunLoopContainsSource(CFRunLoopGetMain(), subject.source, .defaultMode))
        BrowserURLChangeObserver.drainRegistrationQueueForTesting()
        XCTAssertNil(subject.context)
    }

    @MainActor
    func testHotkeyManagerDeallocatesCleanlyWithoutTeardownAfterReconfigure() async {
        for _ in 0..<5 {
            weak var weakManager: HotkeyManager?
            do {
                let manager = HotkeyManager()
                weakManager = manager
                manager.reconfigure(triggers: [.fn], mode: .hold, holdToTalkLockEnabled: true)
                manager.reconfigure(triggers: [.rightOption], mode: .hold, holdToTalkLockEnabled: true)
            }
            await Task.yield()
            XCTAssertNil(weakManager)
        }
    }

    @MainActor
    func testHotkeyCallbackContextStaysAliveAcrossTimedOutTeardownAndReleasesAfterDrain() async throws {
        let inputLoop = InputRunLoopThread(name: "test.hotkey.timeout.drain", syncTimeout: 0.05)
        let callbackEntered = DispatchSemaphore(value: 0)
        let releaseCallback = DispatchSemaphore(value: 0)
        let queuedMainTaskFinished = expectation(description: "queued main task ran after teardown")
        weak var weakContext: InputCallbackContext?
        var retainedPointerValue: UInt = 0
        let queuedMainTaskRanAfterTeardown = OSAllocatedUnfairLock(initialState: false)

        do {
            var manager: HotkeyManager? = HotkeyManager()
            let context = InputCallbackContext(
                manager: manager!,
                spaceChordSuppressionState: SpaceChordSuppressionState(),
                triggerDownOffMainHandler: OSAllocatedUnfairLock(initialState: nil)
            )
            weakContext = context
            let handle = RetainedCallbackHandle(retaining: context)
            retainedPointerValue = UInt(bitPattern: handle.opaquePointer)

            // Capture inputLoop's run loop and simulate an active stalled callback on it.
            var runLoopRef: CFRunLoop?
            XCTAssertTrue(inputLoop.performSync { runLoopRef = $0 })
            let targetLoop = try XCTUnwrap(runLoopRef)

            let pointerAddress = retainedPointerValue
            CFRunLoopPerformBlock(targetLoop, CFRunLoopMode.defaultMode.rawValue) {
                guard let raw = UnsafeMutableRawPointer(bitPattern: pointerAddress) else {
                    XCTFail("Missing callback context pointer")
                    return
                }
                let ctx = Unmanaged<InputCallbackContext>.fromOpaque(raw).takeUnretainedValue()
                Task { @MainActor [weak manager = ctx.activeManager(), ctx] in
                    defer { queuedMainTaskFinished.fulfill() }
                    guard !ctx.isInvalidated, manager != nil else { return }
                    queuedMainTaskRanAfterTeardown.withLock { $0 = true }
                }
                callbackEntered.signal()
                _ = releaseCallback.wait(timeout: .now() + 5)
                XCTAssertNil(ctx.activeManager(), "Manager access after teardown invalidation must return nil safely")
                XCTAssertTrue(ctx.isInvalidated)
            }
            CFRunLoopWakeUp(targetLoop)
            // Block @MainActor synchronously so the queued Task stays pending until after detach invalidates `context`.
            XCTAssertEqual(callbackEntered.wait(timeout: .now() + 2), .success)

            var sourceCtx = CFRunLoopSourceContext()
            let source = try XCTUnwrap(CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &sourceCtx))

            // Teardown times out in 50ms while callback is still active -> must keep context alive until drain.
            HotkeyManager.detachEventTap(
                tap: nil,
                source: source,
                context: context,
                handle: handle,
                inputRunLoop: inputLoop
            )
            manager = nil
        }

        // While the input thread is STILL inside the callback, `weakContext` must remain alive.
        XCTAssertNotNil(weakContext)
        XCTAssertTrue(weakContext?.isInvalidated == true)

        releaseCallback.signal()

        let drained = expectation(description: "queued teardown block released handle")
        XCTAssertTrue(inputLoop.performSync { _ in
            drained.fulfill()
        })
        await fulfillment(of: [drained, queuedMainTaskFinished], timeout: 2)
        await Task.yield()
        inputLoop.stop()

        XCTAssertFalse(queuedMainTaskRanAfterTeardown.withLock { $0 })
        XCTAssertNil(weakContext, "Context must be released once the queued teardown block completes")
    }

    // MARK: - Shutdown CoreML/MPSGraph race prevention

    @available(macOS 15.0, *)
    func testAppTerminationGateAbortsInferenceBackendsBeforeModelPrediction() async throws {
        defer { AppTerminationGate.resetForTesting() }

        AppTerminationGate.resetForTesting()
        XCTAssertFalse(AppTerminationGate.isTerminating)

        AppTerminationGate.markTerminating()
        XCTAssertTrue(AppTerminationGate.isTerminating)

        let nemotronBackend = MeetingNemotron35LiteBackend()
        do {
            _ = try await nemotronBackend.transcribeSegments([0.1, 0.2], locale: Locale(identifier: "en"))
            XCTFail("Expected CancellationError when AppTerminationGate is active")
        } catch is CancellationError {
            // Expected
        }

        let cohereBackend = MeetingCohereBackend()
        do {
            _ = try await cohereBackend.transcribeSegments([0.1, 0.2], locale: Locale(identifier: "en"))
            XCTFail("Expected CancellationError when AppTerminationGate is active")
        } catch is CancellationError {
            // Expected
        }

        AppTerminationGate.resetForTesting()
        XCTAssertFalse(AppTerminationGate.isTerminating)
    }

    @MainActor
    func testEndSessionForTerminationQuiescesAndTracksHungBackgroundInferenceTasks() async throws {
        defer { AppTerminationGate.resetForTesting() }

        // Case A: Responsive task exits before termination deadline -> quiesced == true
        let responsiveWriter = try MeetingSessionWriter(sessionID: UUID())
        let responsiveManager = MeetingRecorderManager()
        let responsiveEngine = MeetingTranscriptionEngine()
        let responsiveBackend = TerminationTestBackend()
        XCTAssertTrue(responsiveManager.configureForStopTesting(writer: responsiveWriter, engine: responsiveEngine))
        let responsiveTask = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        responsiveEngine.configureForTeardownTesting(micBackend: responsiveBackend, micTranscriberTask: responsiveTask)
        responsiveManager.terminationTeardownPolicyForTesting = .finalize(
            flushTimeout: .milliseconds(50),
            cancelGrace: .milliseconds(250)
        )

        let cleanQuiesce = await responsiveManager.prepareForApplicationTermination()
        XCTAssertTrue(cleanQuiesce)
        XCTAssertFalse(responsiveManager.hasUnexitedBackgroundInferenceTasks)
        XCTAssertTrue(responsiveBackend.didTearDown)
        await responsiveWriter.deleteFile()

        // Case B: Non-cooperative hung thread blocks beyond cancelGrace -> reports not quiesced and avoids premature tearDown
        let hungWriter = try MeetingSessionWriter(sessionID: UUID())
        let hungManager = MeetingRecorderManager()
        let hungEngine = MeetingTranscriptionEngine()
        let hungBackend = TerminationTestBackend()
        let semaphore = DispatchSemaphore(value: 0)
        let entered = expectation(description: "hung inference entered")
        XCTAssertTrue(hungManager.configureForStopTesting(writer: hungWriter, engine: hungEngine))
        let hungTask = Task.detached {
            entered.fulfill()
            // Simulate a non-cooperative blocking CoreML call off-main without emitting async-semaphore warning.
            Self.waitSyncOnSemaphore(semaphore)
        }
        hungEngine.configureForTeardownTesting(micBackend: hungBackend, micTranscriberTask: hungTask)
        hungManager.terminationTeardownPolicyForTesting = .finalize(
            flushTimeout: .milliseconds(20),
            cancelGrace: .milliseconds(30)
        )
        await fulfillment(of: [entered], timeout: 2)

        let hungQuiesce = await hungManager.prepareForApplicationTermination()
        XCTAssertFalse(hungQuiesce)
        XCTAssertTrue(hungManager.hasUnexitedBackgroundInferenceTasks)
        XCTAssertFalse(hungBackend.didTearDown)

        semaphore.signal()
        let drained = await hungBackend.waitForTearDown(timeoutSeconds: 2.0)
        XCTAssertTrue(drained)
        XCTAssertFalse(hungManager.hasUnexitedBackgroundInferenceTasks)
        await hungWriter.deleteFile()
    }

    @MainActor
    func testAppStateNeedsDeferredTerminationPreparesMarkerAndQuiesces() async throws {
        defer {
            AppTerminationGate.resetForTesting()
            InterruptedMeetingMarkerStore.clear()
        }
        InterruptedMeetingMarkerStore.clear()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrashRegressionTermination-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil
        XCTAssertFalse(appState.needsDeferredTermination)

        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        let sessionID = UUID()
        manager.debugBeginSyntheticRecordingForTesting(sessionID: sessionID)
        XCTAssertTrue(appState.needsDeferredTermination)

        let readiness = await appState.prepareForApplicationTermination(timeout: .seconds(2))
        XCTAssertTrue(readiness.allInferenceQuiesced)
        XCTAssertTrue(AppTerminationGate.isTerminating)
        XCTAssertEqual(InterruptedMeetingMarkerStore.loadValid()?.meetingID, sessionID)
        XCTAssertFalse(appState.needsDeferredTermination)
    }

    @MainActor
    func testNeedsDeferredTerminationRemainsTrueWhileBackgroundInferenceLingers() async throws {
        defer { AppTerminationGate.resetForTesting() }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrashRegressionLingering-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil

        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        let writer = try MeetingSessionWriter(sessionID: UUID())
        let engine = MeetingTranscriptionEngine()
        let backend = TerminationTestBackend()
        let semaphore = DispatchSemaphore(value: 0)
        let entered = expectation(description: "hung inference entered")
        XCTAssertTrue(manager.configureForStopTesting(writer: writer, engine: engine))
        let hungTask = Task.detached {
            entered.fulfill()
            Self.waitSyncOnSemaphore(semaphore)
        }
        engine.configureForTeardownTesting(micBackend: backend, micTranscriberTask: hungTask)
        manager.terminationTeardownPolicyForTesting = .finalize(
            flushTimeout: .milliseconds(20),
            cancelGrace: .milliseconds(30)
        )
        await fulfillment(of: [entered], timeout: 2)

        await manager.endSession(forTermination: true)
        XCTAssertFalse(manager.isRecording)
        XCTAssertFalse(manager.isFinalizing)
        XCTAssertTrue(manager.hasUnexitedBackgroundInferenceTasks)
        XCTAssertTrue(appState.needsDeferredTermination, "Idle recorder must still defer termination while CoreML inference lingers")

        semaphore.signal()
        let drained = await backend.waitForTearDown(timeoutSeconds: 2.0)
        XCTAssertTrue(drained)
        let drainDeadline = ContinuousClock.now + .seconds(1)
        while manager.hasUnexitedBackgroundInferenceTasks && ContinuousClock.now < drainDeadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(manager.hasUnexitedBackgroundInferenceTasks)
        XCTAssertFalse(appState.needsDeferredTermination)
        await writer.deleteFile()
    }

    @MainActor
    func testPrepareForApplicationTerminationReturnsPromptlyWhenCleanupBlocks() async throws {
        defer {
            AppTerminationGate.resetForTesting()
            InterruptedMeetingMarkerStore.clear()
        }
        InterruptedMeetingMarkerStore.clear()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrashRegressionTimeout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil

        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        let writer = try MeetingSessionWriter(sessionID: UUID())
        let engine = MeetingTranscriptionEngine()
        let backend = TerminationTestBackend()
        let semaphore = DispatchSemaphore(value: 0)
        defer { semaphore.signal() }
        let entered = expectation(description: "non-cooperative worker entered")
        XCTAssertTrue(manager.configureForStopTesting(writer: writer, engine: engine))
        let hungTask = Task.detached {
            entered.fulfill()
            Self.waitSyncOnSemaphore(semaphore)
        }
        engine.configureForTeardownTesting(micBackend: backend, micTranscriberTask: hungTask)
        manager.terminationTeardownPolicyForTesting = .finalize(
            flushTimeout: .seconds(2),
            cancelGrace: .seconds(2)
        )
        await fulfillment(of: [entered], timeout: 2)

        let clock = ContinuousClock()
        let start = clock.now
        let readiness = await appState.prepareForApplicationTermination(timeout: .milliseconds(120))
        let elapsed = start.duration(to: clock.now)

        XCTAssertFalse(readiness.allInferenceQuiesced)
        XCTAssertTrue(AppTerminationGate.isTerminating)
        XCTAssertLessThan(elapsed, .milliseconds(800), "Deadline must not block waiting on non-cooperative cleanup")
        semaphore.signal()
        _ = await backend.waitForTearDown(timeoutSeconds: 2.0)
        await writer.deleteFile()
    }

    private nonisolated static func waitSyncOnSemaphore(_ semaphore: DispatchSemaphore) {
        _ = semaphore.wait(timeout: .now() + .seconds(5))
    }
}

private final class TerminationTestBackend: MeetingTranscriptionBackend, @unchecked Sendable {
    let displayName = "TerminationTestBackend"
    private let state = OSAllocatedUnfairLock(initialState: false)
    private let waiters = OSAllocatedUnfairLock(initialState: [CheckedContinuation<Void, Never>]())

    var didTearDown: Bool { state.withLock { $0 } }

    func prepare(onStatus: @Sendable (String) -> Void) async throws {}
    func transcribe(_ samples: [Float], locale: Locale) async throws -> String { "" }

    func tearDown() async {
        state.withLock { $0 = true }
        let continuations = waiters.withLock {
            let list = $0
            $0.removeAll()
            return list
        }
        continuations.forEach { $0.resume() }
    }

    func waitForTearDown(timeoutSeconds: TimeInterval) async -> Bool {
        if didTearDown { return true }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    let alreadyDone = self.state.withLock { done -> Bool in
                        if done { return true }
                        self.waiters.withLock { $0.append(continuation) }
                        return false
                    }
                    if alreadyDone {
                        continuation.resume()
                    }
                }
                return true
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}
