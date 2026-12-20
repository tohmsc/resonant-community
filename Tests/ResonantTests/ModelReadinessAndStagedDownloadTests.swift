import CryptoKit
import CTranscribe
import Darwin
import FluidAudio
import Foundation
import os
import XCTest
@testable import Resonant

@MainActor
final class ModelReadinessAndStagedDownloadTests: XCTestCase {

    func testNormalizedModelReadyNameStripsDuplicateSuffix() {
        XCTAssertEqual(GlassCircleController.normalizedModelReadyName("Parakeet v3 is ready"), "Parakeet v3")
        XCTAssertEqual(GlassCircleController.normalizedModelReadyName("Parakeet v3 IS READY"), "Parakeet v3")
        XCTAssertEqual(GlassCircleController.normalizedModelReadyName("  Parakeet v3  "), "Parakeet v3")
        XCTAssertEqual(GlassCircleController.normalizedModelReadyName("   "), "")
        XCTAssertEqual(GlassCircleController.normalizedModelReadyName("is ready"), "")
        XCTAssertEqual(GlassCircleController.normalizedModelReadyName("  IS READY  "), "")
    }

    func testShouldClearModelStatusMatchesCompletedModelAcrossPillStatuses() {
        let matchingNeeds = PillModelStatus(
            id: UUID(),
            kind: .needsDownload(
                modelID: "cohere-transcribe-2-nano-q8",
                modelName: "Cohere Transcribe 2 Nano",
                sizeLabel: "528 MB",
                duringRecording: false,
                fallback: nil
            )
        )
        XCTAssertTrue(
            AppState.shouldClearModelStatus(
                matchingNeeds,
                forCompletedModelID: "cohere-transcribe-2-nano-q8",
                modelDisplayName: "Cohere Transcribe 2 Nano",
                succeeded: true
            )
        )
        XCTAssertFalse(
            AppState.shouldClearModelStatus(
                matchingNeeds,
                forCompletedModelID: "cohere-transcribe-2-nano-q8",
                modelDisplayName: "Cohere Transcribe 2 Nano",
                succeeded: false
            )
        )
        XCTAssertFalse(
            AppState.shouldClearModelStatus(
                matchingNeeds,
                forCompletedModelID: "parakeet-tdt-0.6b-v3",
                modelDisplayName: "Parakeet v3",
                succeeded: true
            )
        )

        let downloadingForNext = PillModelStatus(
            id: UUID(),
            kind: .downloadingForNext(
                modelID: "cohere-transcribe-2-nano-q8",
                modelName: "Cohere Transcribe 2 Nano",
                isLoading: false,
                progress: 0.4,
                currentModelName: "Parakeet v3"
            )
        )
        XCTAssertTrue(
            AppState.shouldClearModelStatus(
                downloadingForNext,
                forCompletedModelID: "cohere-transcribe-2-nano-q8",
                modelDisplayName: "Cohere Transcribe 2 Nano",
                succeeded: false
            )
        )

        let matchingUnavailable = PillModelStatus(
            id: UUID(),
            kind: .unavailable(
                modelName: "Bark 3.0 Clean",
                detail: "Not enough free disk space",
                fallback: nil
            )
        )
        XCTAssertTrue(
            AppState.shouldClearModelStatus(
                matchingUnavailable,
                forCompletedModelID: "bark-3.0-clean",
                modelDisplayName: "Bark 3.0 Clean (Beta)",
                succeeded: true
            )
        )
    }

    func testStartingDownloadMessageAvoidsFalseInProgressCopyAndIsWaitingMessage() {
        let message = DictationModelDownloadGuidance.startingDownloadMessage(
            modelName: "Parakeet v3",
            recentlyChosen: false
        )
        XCTAssertFalse(message.lowercased().contains("is still downloading"))
        XCTAssertFalse(message.lowercased().contains("loading"))
        XCTAssertFalse(message.lowercased().contains("preparing"))
        XCTAssertTrue(DictationModelDownloadGuidance.isStartingDownload(message))
        XCTAssertTrue(DictationModelDownloadGuidance.isWaitingMessage(message))
        XCTAssertNil(DictationModelDownloadGuidance.parseDownloading(message))
    }

    func testGlassPillMenuProviderMapsFailedStatusAccordingToDownloadState() {
        let missingFailed = GlassPillMenuProvider.modelOptionStatus(
            for: .failed(phase: .download, message: "Network offline"),
            isDownloaded: false,
            downloadSizeBytes: 500_000_000
        )
        XCTAssertEqual(missingFailed, .needsDownload(sizeLabel: "500 MB"))

        let downloadedFailed = GlassPillMenuProvider.modelOptionStatus(
            for: .failed(phase: .load, message: "Load timed out"),
            isDownloaded: true,
            downloadSizeBytes: 500_000_000
        )
        XCTAssertEqual(downloadedFailed, .downloaded)
    }

    func testGlassPillAvailabilityCacheInvalidatesOnNonActiveDownloadStateChange() {
        let active = ReadinessStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)
        let secondary = ReadinessStubTranscriber(id: "cohere-transcribe-2-nano-q8", displayName: "Cohere Nano", downloaded: false, loaded: false)
        let registry = ModelRegistry(adapters: [active, secondary], captureAnalytics: { _, _ in }, diskSpaceCheck: { _ in })
        let cache = GlassPillModelAvailabilityCache()

        let initial = cache.options(for: registry, openToken: 1)
        XCTAssertEqual(initial.first(where: { $0.id == secondary.id })?.status, .needsDownload(sizeLabel: "500 MB"))

        secondary.isDownloaded = true
        let updated = cache.options(for: registry, openToken: 1)
        XCTAssertEqual(updated.first(where: { $0.id == secondary.id })?.status, .downloaded)
    }

    func testStagedDownloadKeepsActiveModelReadyUntilLoadSucceedsThenPromotes() async throws {
        let activeModel = ReadinessStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)
        let targetModel = ReadinessStubTranscriber(id: "cohere-transcribe-2-nano-q8", displayName: "Cohere Transcribe 2 Nano", downloaded: false, loaded: false)
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let (loadStream, loadContinuation) = AsyncStream<Void>.makeStream()
        targetModel.holdDownloadStream = stream
        targetModel.holdLoadStream = loadStream

        var events: [(String, [String: Any])] = []
        let completionExpectation = expectation(description: "staged preparation completed")
        var observedCompletion: ModelPreparationCompletion?

        let registry = ModelRegistry(
            adapters: [activeModel, targetModel],
            captureAnalytics: { events.append(($0, $1)) },
            diskSpaceCheck: { _ in }
        )
        registry.onPreparationFinished = { completion in
            observedCompletion = completion
            completionExpectation.fulfill()
        }

        XCTAssertTrue(registry.startStagedDownloadAndSwitch(id: targetModel.id, source: .settings, persistSelection: false))
        XCTAssertEqual(registry.active?.id, activeModel.id)
        XCTAssertTrue(registry.activeIsReady)
        XCTAssertEqual(registry.stagedDownloadModelID, targetModel.id)
        XCTAssertFalse(registry.stagedDownloadIsLoading)
        XCTAssertTrue(registry.isAnyDictationDownloadInFlight)
        XCTAssertEqual(registry.availabilityStatus(for: targetModel), .downloading(progress: 0))

        // Snapshot exposes active model as in-use/ready while target shows downloading.
        let snap = WebUIBridge.makeModelsSnapshot(
            registry: registry,
            activeMeetingBackend: .cohere2Nano,
            isMeetingRecording: false,
            meetingDownloadingKind: nil,
            meetingDownloadProgress: 0,
            meetingDownloadError: nil,
            roomSpeakerDownloaded: false,
            roomSpeakerDownloading: false,
            roomSpeakerProgress: 0,
            roomSpeakerError: nil,
            recordingSpeakerDownloaded: false,
            recordingSpeakerDownloading: false,
            recordingSpeakerProgress: 0,
            recordingSpeakerError: nil,
            meetingDownloadedLookup: { _ in false }
        )
        XCTAssertTrue(snap.isDictationBusy)
        XCTAssertTrue(snap.isMeetingDownloading)
        XCTAssertEqual(snap.activeDictationModelId, activeModel.id)
        XCTAssertEqual(snap.dictation.first(where: { $0.id == targetModel.id })?.isDownloading, true)
        XCTAssertEqual(snap.meeting.first(where: { $0.id == "cohere2Nano" })?.isDownloading, true)

        // Attempting to delete active model refuses while staged download is in flight.
        XCTAssertThrowsError(try registry.deleteDownloadedModel(id: activeModel.id)) { error in
            XCTAssertEqual(error as? ModelRegistryDeleteError, .downloadInProgress)
        }

        // Finish download; active model MUST still remain Parakeet until target finishes loading.
        continuation.finish()
        let loadDeadline = Date().addingTimeInterval(2.0)
        while !registry.stagedDownloadIsLoading && Date() < loadDeadline {
            await Task.yield()
        }
        XCTAssertTrue(registry.stagedDownloadIsLoading)
        XCTAssertEqual(registry.active?.id, activeModel.id)
        XCTAssertTrue(registry.activeIsReady)
        XCTAssertEqual(registry.availabilityStatus(for: targetModel), .loading)

        loadContinuation.finish()
        await fulfillment(of: [completionExpectation], timeout: 3.0)

        XCTAssertEqual(observedCompletion?.modelID, targetModel.id)
        XCTAssertEqual(observedCompletion?.didDownload, true)
        XCTAssertTrue(observedCompletion?.succeeded == true)
        XCTAssertEqual(registry.active?.id, targetModel.id)
        XCTAssertTrue(registry.activeIsReady)
        XCTAssertNil(registry.stagedDownloadModelID)
        XCTAssertFalse(registry.stagedDownloadIsLoading)
        XCTAssertEqual(events.map(\.0), ["model_prepare_started", "model_prepare_succeeded"])
    }

    func testStagedSelfLoadingAdapterFiresCompletionNotification() async throws {
        let activeModel = ReadinessStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)
        let unifiedModel = ReadinessStubTranscriber(id: "parakeet-unified", displayName: "Parakeet Unified", downloaded: false, loaded: false)
        unifiedModel.selfLoadDuringDownload = true

        let completionExpectation = expectation(description: "self-loading staged completion")
        var observedCompletion: ModelPreparationCompletion?
        let registry = ModelRegistry(
            adapters: [activeModel, unifiedModel],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        registry.onPreparationFinished = { completion in
            observedCompletion = completion
            completionExpectation.fulfill()
        }

        XCTAssertTrue(registry.startStagedDownloadAndSwitch(id: unifiedModel.id, source: .settings, persistSelection: false))
        await fulfillment(of: [completionExpectation], timeout: 2.0)

        XCTAssertEqual(observedCompletion?.modelID, unifiedModel.id)
        XCTAssertTrue(observedCompletion?.succeeded == true)
        XCTAssertEqual(observedCompletion?.didDownload, true)
        XCTAssertEqual(registry.active?.id, unifiedModel.id)
        XCTAssertTrue(registry.activeIsReady)
    }

    func testStagedLoadFailurePreservesWorkingActiveModelAndSetsTargetError() async throws {
        let activeModel = ReadinessStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)
        let targetModel = ReadinessStubTranscriber(id: "cohere-transcribe-2-nano-q8", displayName: "Cohere Transcribe 2 Nano", downloaded: false, loaded: false)
        targetModel.preservesVerifiedDownloadOnLoadTimeout = true
        targetModel.integrity = .verified
        targetModel.loadError = TranscriberError.notLoaded

        let completionExpectation = expectation(description: "staged load failure completion")
        var observedCompletion: ModelPreparationCompletion?
        var events: [(String, [String: Any])] = []
        let registry = ModelRegistry(
            adapters: [activeModel, targetModel],
            captureAnalytics: { events.append(($0, $1)) },
            diskSpaceCheck: { _ in }
        )
        registry.onPreparationFinished = { completion in
            observedCompletion = completion
            completionExpectation.fulfill()
        }

        XCTAssertTrue(registry.startStagedDownloadAndSwitch(id: targetModel.id, source: .settings, persistSelection: false))
        await fulfillment(of: [completionExpectation], timeout: 2.0)

        XCTAssertEqual(registry.active?.id, activeModel.id)
        XCTAssertTrue(registry.activeIsReady)
        XCTAssertNil(registry.stagedDownloadModelID)
        XCTAssertFalse(registry.stagedDownloadIsLoading)
        XCTAssertEqual(registry.stagedDownloadErrorModelID, targetModel.id)
        XCTAssertNotNil(registry.stagedDownloadError)
        if case .failed(let phase, let message) = registry.availabilityStatus(for: targetModel) {
            XCTAssertEqual(phase, .load)
            XCTAssertFalse(message.isEmpty)
        } else {
            XCTFail("Expected staged .failed(phase: .load) availability status")
        }
        XCTAssertEqual(observedCompletion?.modelID, targetModel.id)
        XCTAssertEqual(observedCompletion?.failedPhase, .load)
        XCTAssertEqual(events.map(\.0), ["model_prepare_started", "model_prepare_failed"])
    }

    func testReleaseAfterUseDoesNotUnloadStagedModelWhileWarming() async throws {
        let workingModel = ReadinessStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)
        let targetModel = ReadinessStubTranscriber(id: "cohere-transcribe-2-nano-q8", displayName: "Cohere Transcribe 2 Nano", downloaded: true, loaded: false)
        targetModel.reportsHeldResourcesWhileLoading = true
        targetModel.cancelLoadOnUnload = true

        var loadContinuation: AsyncStream<Void>.Continuation!
        targetModel.holdLoadStream = AsyncStream { loadContinuation = $0 }
        let loadStarted = expectation(description: "staged target started warming")
        targetModel.onLoadStarted = { loadStarted.fulfill() }

        let completionExpectation = expectation(description: "staged warm completed after releaseAfterUse")
        let registry = ModelRegistry(
            adapters: [workingModel, targetModel],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        registry.onPreparationFinished = { _ in
            completionExpectation.fulfill()
        }

        XCTAssertTrue(registry.startStagedDownloadAndSwitch(id: targetModel.id, source: .settings, persistSelection: false))
        await fulfillment(of: [loadStarted], timeout: 2.0)
        XCTAssertTrue(targetModel.hasHeldResources)

        registry.retainForUse(workingModel)
        registry.releaseAfterUse(workingModel)
        XCTAssertEqual(targetModel.unloadCalls, 0)

        loadContinuation.finish()
        await fulfillment(of: [completionExpectation], timeout: 2.0)

        XCTAssertEqual(registry.active?.id, targetModel.id)
        XCTAssertTrue(targetModel.isLoaded)
        XCTAssertEqual(targetModel.unloadCalls, 0)
        XCTAssertFalse(workingModel.isLoaded)
    }

    func testStagedDownloadFailurePreservesWorkingActiveModelAndSetsRowError() async throws {
        let activeModel = ReadinessStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)
        let targetModel = ReadinessStubTranscriber(id: "qwen3-asr-0.6b", displayName: "Qwen3 ASR", downloaded: false, loaded: false)
        targetModel.downloadError = URLError(.notConnectedToInternet)

        var events: [(String, [String: Any])] = []
        let registry = ModelRegistry(
            adapters: [activeModel, targetModel],
            captureAnalytics: { events.append(($0, $1)) },
            diskSpaceCheck: { _ in },
            waitBeforeDownloadRetry: { _ in }
        )

        XCTAssertTrue(registry.startStagedDownloadAndSwitch(id: targetModel.id, source: .settings, persistSelection: false))
        let deadline = Date().addingTimeInterval(2.0)
        while registry.stagedDownloadModelID != nil && Date() < deadline {
            await Task.yield()
        }

        XCTAssertEqual(registry.active?.id, activeModel.id)
        XCTAssertTrue(registry.activeIsReady)
        XCTAssertNil(registry.stagedDownloadModelID)
        XCTAssertEqual(registry.stagedDownloadErrorModelID, targetModel.id)
        XCTAssertNotNil(registry.stagedDownloadError)
        XCTAssertEqual(events.map(\.0), ["model_prepare_started", "model_prepare_failed"])
        XCTAssertEqual(events[1].1["download_retry_count"] as? Int, 2)
    }

    func testVerifiedModelIntegrityPreservesVerifiedAndUnverifiableButPurgesCorruptAndNoManifest() async throws {
        for integrity in [DownloadedModelIntegrity.verified, .unverifiable] {
            let model = ReadinessStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: false)
            model.preservesVerifiedDownloadOnLoadTimeout = true
            model.integrity = integrity
            model.loadError = TranscriberError.notLoaded

            let registry = ModelRegistry(
                adapters: [model],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            )
            do {
                try await registry.prepareActive(source: .settings)
                XCTFail("Expected load error to be rethrown for \(integrity)")
            } catch {
                // Expected
            }
            XCTAssertEqual(model.purgeCalls, 0)
            XCTAssertEqual(model.downloadCalls, 0)
        }

        for integrity in [DownloadedModelIntegrity.corrupt, .noManifest] {
            let model = ReadinessStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: false)
            model.preservesVerifiedDownloadOnLoadTimeout = true
            model.integrity = integrity
            model.loadError = TranscriberError.notLoaded
            model.clearLoadErrorOnPurge = true

            let registry = ModelRegistry(
                adapters: [model],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            )
            try await registry.prepareActive(source: .settings)
            XCTAssertEqual(model.purgeCalls, 1)
            XCTAssertEqual(model.downloadCalls, 1)
            XCTAssertTrue(registry.activeIsReady)
        }
    }

    func testCancellingDuringIntegrityVerificationDoesNotPurgeCache() async throws {
        let model = ReadinessStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: false)
        model.preservesVerifiedDownloadOnLoadTimeout = true
        model.loadError = TranscriberError.notLoaded
        let (verifyStream, verifyContinuation) = AsyncStream<Void>.makeStream()
        model.holdVerifyStream = verifyStream
        let verifyStarted = expectation(description: "integrity check started")
        model.onVerifyStarted = { verifyStarted.fulfill() }

        let registry = ModelRegistry(
            adapters: [model],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )

        let task = Task {
            try await registry.prepareActive(source: .settings)
        }
        await fulfillment(of: [verifyStarted], timeout: 2.0)
        task.cancel()
        verifyContinuation.finish()

        do {
            try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        XCTAssertEqual(model.purgeCalls, 0)
        XCTAssertEqual(model.downloadCalls, 0)
    }

    func testDynamicDispatchThroughProtocolExistentialForCacheBytesAndHeldResources() {
        let stub = ReadinessStubTranscriber(
            id: "stub",
            displayName: "Stub",
            downloaded: true,
            loaded: false,
            onDiskCacheBytes: 123_456,
            hasHeldResources: true
        )
        let existential: any Transcriber = stub
        XCTAssertEqual(existential.onDiskCacheBytes, 123_456)
        XCTAssertTrue(existential.hasHeldResources)
    }

    func testDeleteDownloadedActiveModelSelectsDownloadedFallback() throws {
        let first = ReadinessStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)
        let second = ReadinessStubTranscriber(id: "cohere-transcribe-2-nano-q8", displayName: "Cohere Nano", downloaded: true, loaded: false)
        let registry = ModelRegistry(adapters: [first, second], captureAnalytics: { _, _ in }, diskSpaceCheck: { _ in })

        try registry.deleteDownloadedModel(id: first.id, persistFallbackSelection: false)
        XCTAssertEqual(registry.active?.id, second.id)
        XCTAssertFalse(first.isDownloaded)
    }

    func testCohere2LoadErrorClassifiesUnsupportedAsResourceUnavailable() {
        let archError = CohereTranscribe2Handle.loadError(for: TRANSCRIBE_ERR_UNSUPPORTED_ARCH)
        let variantError = CohereTranscribe2Handle.loadError(for: TRANSCRIBE_ERR_UNSUPPORTED_VARIANT)
        let ggufError = CohereTranscribe2Handle.loadError(for: TRANSCRIBE_ERR_GGUF)
        let missingError = CohereTranscribe2Handle.loadError(for: TRANSCRIBE_ERR_FILE_NOT_FOUND)

        if case .resourceUnavailable = archError {} else {
            XCTFail("Expected resourceUnavailable for TRANSCRIBE_ERR_UNSUPPORTED_ARCH")
        }
        if case .resourceUnavailable = variantError {} else {
            XCTFail("Expected resourceUnavailable for TRANSCRIBE_ERR_UNSUPPORTED_VARIANT")
        }
        if case .corruptOrMissingFile = ggufError {} else {
            XCTFail("Expected corruptOrMissingFile for TRANSCRIBE_ERR_GGUF")
        }
        if case .corruptOrMissingFile = missingError {} else {
            XCTFail("Expected corruptOrMissingFile for TRANSCRIBE_ERR_FILE_NOT_FOUND")
        }

        XCTAssertEqual(CohereTranscribe2Adapter.Variant.nano.manifest.repo, ModelFileManifest.cohereTranscribe2Nano.repo)
        XCTAssertEqual(CohereTranscribe2Adapter.Variant.large.manifest.repo, ModelFileManifest.cohereTranscribe2Large.repo)
    }

    func testAdapterIntegrityAndSizeParity() {
        XCTAssertTrue(FluidAudioAdapter(variant: .parakeetV3).preservesVerifiedDownloadOnLoadTimeout)
        XCTAssertFalse(FluidAudioAdapter(variant: .parakeetUltra).preservesVerifiedDownloadOnLoadTimeout)
        if #available(macOS 15, *) {
            let qwen = Qwen3AudioAdapter()
            XCTAssertEqual(qwen.downloadSizeBytes, ModelFileManifest.qwen3AsrF32.totalBytes)
            XCTAssertTrue(qwen.preservesVerifiedDownloadOnLoadTimeout)
            XCTAssertTrue(qwen.description.contains(ModelFileManifest.qwen3AsrF32.approximateSizeText))
        }
        XCTAssertEqual(
            MeetingBackendDownloader.downloadSizeText(.qwen3),
            ModelFileManifest.qwen3AsrF32.approximateSizeText
        )
    }

    func testResumableDownloaderVerifyManifestStatesAndCancellation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VerifyManifest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data("verified-model-bytes".utf8)
        let fileURL = dir.appendingPathComponent("weights.bin")
        try payload.write(to: fileURL)
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let manifest = ModelFileManifest(
            repo: "org/repo",
            revision: String(repeating: "a", count: 40),
            files: [.init(path: "weights.bin", size: Int64(payload.count), sha256: digest)]
        )

        let intact = try await ResumableModelDownloader.verifyManifest(manifest, in: dir)
        XCTAssertEqual(intact, .verified)

        try Data("corrupted-same-len!!".utf8).write(to: fileURL)
        let tampered = try await ResumableModelDownloader.verifyManifest(manifest, in: dir)
        XCTAssertEqual(tampered, .corrupt)

        try FileManager.default.removeItem(at: fileURL)
        let missing = try await ResumableModelDownloader.verifyManifest(manifest, in: dir)
        XCTAssertEqual(missing, .corrupt)

        if geteuid() != 0 {
            let lockedSubdir = dir.appendingPathComponent("locked-subdir", isDirectory: true)
            try FileManager.default.createDirectory(at: lockedSubdir, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedSubdir.path)
            }
            let lockedFileURL = lockedSubdir.appendingPathComponent("weights.bin")
            try payload.write(to: lockedFileURL)
            let nestedManifest = ModelFileManifest(
                repo: "org/repo",
                revision: String(repeating: "a", count: 40),
                files: [.init(path: "locked-subdir/weights.bin", size: Int64(payload.count), sha256: digest)]
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedSubdir.path)
            let unverifiable = try await ResumableModelDownloader.verifyManifest(nestedManifest, in: dir)
            XCTAssertEqual(unverifiable, .unverifiable)
        }

        let cancelledTask = Task {
            try await ResumableModelDownloader.verifyManifest(manifest, in: dir)
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
    }

    func testModelDownloadLockCreatesDirectoryAndRespectsCancellation() async throws {
        let lockDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelLockTest-\(UUID().uuidString)/NestedModels", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: lockDir.deletingLastPathComponent()) }

        // 1. Automatically creates missing parent directories.
        let entered = try await ModelDownloadLock.withLock(reportingWaitTo: { _ in }, in: lockDir) {
            true
        }
        XCTAssertTrue(entered)

        // 2. Cancels cleanly when waiting under real EWOULDBLOCK contention without resetting stall ticks.
        let lockFile = lockDir.appendingPathComponent(".resonant-download.lock")
        let fd = open(lockFile.path, O_CREAT | O_RDWR, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer {
            if fd >= 0 {
                flock(fd, LOCK_UN)
                close(fd)
            }
        }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)

        let contentionObserved = OSAllocatedUnfairLock<Bool>(initialState: false)
        let contentionExpectation = expectation(description: "observed EWOULDBLOCK lock contention")
        let waiterTask = Task {
            try await ModelDownloadLock.withLock(
                reportingWaitTo: { _ in },
                in: lockDir,
                onContention: {
                    let shouldFulfill = contentionObserved.withLock { seen -> Bool in
                        guard !seen else { return false }
                        seen = true
                        return true
                    }
                    if shouldFulfill {
                        contentionExpectation.fulfill()
                    }
                }
            ) {
                true
            }
        }
        await fulfillment(of: [contentionExpectation], timeout: 2.0)
        waiterTask.cancel()
        do {
            _ = try await waiterTask.value
            XCTFail("Expected CancellationError when cancelled while waiting on lock")
        } catch is CancellationError {
            // Expected
        }
    }

    func testWorkspaceMigrationQueuesDuringLocalLoadingAndYieldsToExplicitUserSelection() async throws {
        let savedSelectedModelID = SettingsManager.shared.selectedModelId
        defer { SettingsManager.shared.selectedModelId = savedSelectedModelID }

        let launchModel = ReadinessStubTranscriber(id: "cohere-transcribe-2-nano-q8", displayName: "Cohere Nano", downloaded: true, loaded: false)
        let syncedModel = ReadinessStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)
        var loadContinuation: AsyncStream<Void>.Continuation!
        launchModel.holdLoadStream = AsyncStream { loadContinuation = $0 }
        let loadStarted = expectation(description: "launch local model loading started")
        launchModel.onLoadStarted = { loadStarted.fulfill() }

        let finishedExpectation = expectation(description: "launch prep finished and applied queued synced model")
        let registry = ModelRegistry(
            adapters: [launchModel, syncedModel],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        registry.onPreparationFinished = { completion in
            registry.consumePendingSyncedModelSelectionIfReady(after: completion, persistSelection: true)
            finishedExpectation.fulfill()
        }

        let prepTask = Task { try await registry.prepareActive(source: .appLaunch) }
        await fulfillment(of: [loadStarted], timeout: 2.0)
        XCTAssertTrue(registry.isDownloading)
        XCTAssertFalse(registry.isAnyDictationDownloadInFlight)

        registry.applySyncedModelSelection(syncedModel.id, persistSelection: true)
        XCTAssertEqual(registry.active?.id, launchModel.id)
        XCTAssertEqual(registry.pendingSyncedModelID, syncedModel.id)

        loadContinuation.finish()
        try await prepTask.value
        await fulfillment(of: [finishedExpectation], timeout: 2.0)
        XCTAssertEqual(registry.active?.id, syncedModel.id)
        XCTAssertNil(registry.pendingSyncedModelID)

        // Subcase 2: explicit user selection overrides queued workspace migration.
        let launchModel2 = ReadinessStubTranscriber(id: "cohere-transcribe-2-nano-q8", displayName: "Cohere Nano", downloaded: true, loaded: false)
        let syncedModel2 = ReadinessStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)
        let userChoice = ReadinessStubTranscriber(id: "qwen3-asr-0.6b", displayName: "Qwen3 ASR", downloaded: true, loaded: true)
        var loadContinuation2: AsyncStream<Void>.Continuation!
        launchModel2.holdLoadStream = AsyncStream { loadContinuation2 = $0 }
        let loadStarted2 = expectation(description: "second launch load started")
        launchModel2.onLoadStarted = { loadStarted2.fulfill() }

        let cancelledExpectation = expectation(description: "prior launch prep completion after explicit switch")
        let registry2 = ModelRegistry(
            adapters: [launchModel2, syncedModel2, userChoice],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        registry2.onPreparationFinished = { completion in
            registry2.consumePendingSyncedModelSelectionIfReady(after: completion, persistSelection: true)
            cancelledExpectation.fulfill()
        }

        let prepTask2 = Task { try await registry2.prepareActive(source: .appLaunch) }
        await fulfillment(of: [loadStarted2], timeout: 2.0)

        registry2.applySyncedModelSelection(syncedModel2.id, persistSelection: true)
        XCTAssertEqual(registry2.pendingSyncedModelID, syncedModel2.id)

        registry2.select(id: userChoice.id, persistSelection: true)
        loadContinuation2.finish()
        await fulfillment(of: [cancelledExpectation], timeout: 2.0)
        do {
            try await prepTask2.value
        } catch is CancellationError {
            // Expected cancellation of prior launch preparation
        }
        XCTAssertEqual(registry2.active?.id, userChoice.id)
        XCTAssertNil(registry2.pendingSyncedModelID)
    }

    func testRetryingFailedStagedLoadThroughStagedSwitchPreservesWorkingModel() async throws {
        let workingModel = ReadinessStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)
        let targetModel = ReadinessStubTranscriber(id: "cohere-transcribe-2-nano-q8", displayName: "Cohere Transcribe 2 Nano", downloaded: true, loaded: false)
        targetModel.preservesVerifiedDownloadOnLoadTimeout = true
        targetModel.integrity = .verified
        targetModel.loadError = TranscriberError.notLoaded

        let firstFailure = expectation(description: "first staged load failed")
        let secondFailure = expectation(description: "retry staged load failed")
        var failuresSeen = 0
        let registry = ModelRegistry(
            adapters: [workingModel, targetModel],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        registry.onPreparationFinished = { _ in
            failuresSeen += 1
            if failuresSeen == 1 {
                firstFailure.fulfill()
            } else if failuresSeen == 2 {
                secondFailure.fulfill()
            }
        }

        XCTAssertTrue(registry.startStagedDownloadAndSwitch(id: targetModel.id, source: .settings, persistSelection: false))
        XCTAssertTrue(registry.stagedDownloadIsLoading)
        await fulfillment(of: [firstFailure], timeout: 2.0)

        XCTAssertEqual(registry.active?.id, workingModel.id)
        XCTAssertTrue(workingModel.isLoaded)

        // Retrying the downloaded failed row through staged switch must keep workingModel active and ready.
        XCTAssertTrue(registry.startStagedDownloadAndSwitch(id: targetModel.id, source: .settings, persistSelection: false))
        XCTAssertTrue(registry.stagedDownloadIsLoading)
        XCTAssertEqual(registry.active?.id, workingModel.id)
        await fulfillment(of: [secondFailure], timeout: 2.0)

        XCTAssertEqual(registry.active?.id, workingModel.id)
        XCTAssertTrue(registry.activeIsReady)
        XCTAssertTrue(workingModel.isLoaded)
        if case .failed(let phase, _) = registry.availabilityStatus(for: targetModel) {
            XCTAssertEqual(phase, .load)
        } else {
            XCTFail("Expected target model to preserve .failed(phase: .load) after retry failure")
        }
    }

    func testFailedLaunchPreparationAppliesQueuedMigrationWithoutLeavingActiveInFailedState() async throws {
        let savedSelectedModelID = SettingsManager.shared.selectedModelId
        defer { SettingsManager.shared.selectedModelId = savedSelectedModelID }

        let launchModel = ReadinessStubTranscriber(id: "cohere-transcribe-2-nano-q8", displayName: "Cohere Nano", downloaded: true, loaded: false)
        launchModel.preservesVerifiedDownloadOnLoadTimeout = true
        launchModel.integrity = .verified
        launchModel.loadError = TranscriberError.notLoaded
        var loadContinuation: AsyncStream<Void>.Continuation!
        launchModel.holdLoadStream = AsyncStream { loadContinuation = $0 }
        let loadStarted = expectation(description: "launch load started before failure")
        launchModel.onLoadStarted = { loadStarted.fulfill() }

        let syncedModel = ReadinessStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)
        let migratedExpectation = expectation(description: "launch failure finished and applied queued migration")
        let registry = ModelRegistry(
            adapters: [launchModel, syncedModel],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        registry.onPreparationFinished = { completion in
            registry.consumePendingSyncedModelSelectionIfReady(after: completion, persistSelection: true)
            migratedExpectation.fulfill()
        }

        let prepTask = Task { try await registry.prepareActive(source: .appLaunch, joinInFlight: true) }
        await fulfillment(of: [loadStarted], timeout: 2.0)

        registry.applySyncedModelSelection(syncedModel.id, persistSelection: true)
        XCTAssertEqual(registry.pendingSyncedModelID, syncedModel.id)

        loadContinuation.finish()
        await fulfillment(of: [migratedExpectation], timeout: 2.0)
        do {
            try await prepTask.value
            XCTFail("Expected launch preparation error to be thrown")
        } catch {
            // Expected launch failure
        }

        XCTAssertEqual(registry.active?.id, syncedModel.id)
        XCTAssertTrue(registry.activeIsReady)
        XCTAssertNil(registry.pendingSyncedModelID)
    }
}

private final class ReadinessStubTranscriber: Transcriber, @unchecked Sendable {
    let id: String
    let displayName: String
    let description = "stub"
    var isLoaded: Bool
    var isDownloaded: Bool
    let requiresDownload = true
    let downloadSizeBytes: Int64 = 500_000_000
    let modelURL: URL? = nil
    let supportedLanguageCodes: Set<String> = []
    let supportsAutoLanguageDetection = true
    var preservesVerifiedDownloadOnLoadTimeout = false
    let onDiskCacheBytes: Int64
    private let explicitHasHeldResources: Bool?
    var reportsHeldResourcesWhileLoading = false
    var cancelLoadOnUnload = false
    private var isCurrentlyLoading = false
    var hasHeldResources: Bool {
        explicitHasHeldResources ?? (isLoaded || (reportsHeldResourcesWhileLoading && isCurrentlyLoading))
    }

    var integrity: DownloadedModelIntegrity = .noManifest
    var selfLoadDuringDownload = false
    var loadError: Error?
    var downloadError: Error?
    var clearLoadErrorOnPurge = false
    var holdDownloadStream: AsyncStream<Void>?
    var holdLoadStream: AsyncStream<Void>?
    var holdVerifyStream: AsyncStream<Void>?
    var onVerifyStarted: (@Sendable () -> Void)?
    var onLoadStarted: (@Sendable () -> Void)?
    var purgeCalls = 0
    var downloadCalls = 0
    var unloadCalls = 0

    init(
        id: String,
        displayName: String,
        downloaded: Bool,
        loaded: Bool,
        onDiskCacheBytes: Int64 = 0,
        hasHeldResources: Bool? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.isDownloaded = downloaded
        self.isLoaded = loaded
        self.onDiskCacheBytes = onDiskCacheBytes
        self.explicitHasHeldResources = hasHeldResources
    }

    func verifyDownloadedIntegrity() async throws -> DownloadedModelIntegrity {
        onVerifyStarted?()
        if let stream = holdVerifyStream {
            for await _ in stream {}
        }
        try Task.checkCancellation()
        return integrity
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        downloadCalls += 1
        onProgress(ModelDownloadProgress(fraction: 0.2, phase: .downloading))
        if let downloadError {
            throw downloadError
        }
        if let stream = holdDownloadStream {
            for await _ in stream {}
        }
        isDownloaded = true
        if selfLoadDuringDownload {
            isLoaded = true
        }
        onProgress(ModelDownloadProgress(fraction: 1.0, phase: .downloading))
    }

    func load() async throws {
        isCurrentlyLoading = true
        defer { isCurrentlyLoading = false }
        onLoadStarted?()
        if let stream = holdLoadStream {
            for await _ in stream {}
        }
        if cancelLoadOnUnload && unloadCalls > 0 {
            throw CancellationError()
        }
        try Task.checkCancellation()
        if let loadError {
            throw loadError
        }
        isLoaded = true
    }

    func transcribe(audioURL: URL, language: String?) async throws -> String { "" }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String { "" }
    func unload() {
        unloadCalls += 1
        isLoaded = false
    }
    func purgeDownloadedModel() {
        purgeCalls += 1
        isDownloaded = false
        isLoaded = false
        if clearLoadErrorOnPurge {
            loadError = nil
        }
    }
}
