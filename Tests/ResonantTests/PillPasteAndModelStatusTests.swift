import AVFoundation
import Foundation
import Testing
@testable import Resonant

@Suite("Pill Paste Recovery and Model Switch Status")
@MainActor
struct PillPasteAndModelStatusTests {
    @Test
    func errorAutoDismissDisablesTimeoutOnlyForPasteErrors() {
        #expect(NotchErrorPresentationPolicy.autoDismiss(for: .paste) == nil)
        #expect(
            NotchErrorPresentationPolicy.autoDismiss(for: .transcription)
                == NotchErrorPresentationPolicy.autoDismissDuration(for: .transcription)
        )
        #expect(
            NotchErrorPresentationPolicy.autoDismiss(for: .model)
                == NotchErrorPresentationPolicy.autoDismissDuration(for: .model)
        )
        #expect(
            NotchErrorPresentationPolicy.autoDismiss(for: .microphone)
                == NotchErrorPresentationPolicy.autoDismissDuration(for: .microphone)
        )
        #expect(
            NotchErrorPresentationPolicy.autoDismiss(for: .meetingSystemAudio)
                == NotchErrorPresentationPolicy.autoDismissDuration(for: .meetingSystemAudio)
        )
        #expect(
            NotchErrorPresentationPolicy.autoDismiss(for: .generic)
                == NotchErrorPresentationPolicy.autoDismissDuration(for: .generic)
        )
    }

    @Test
    func coordinatorPasteRecoveryAndModelStatusLifecycle() {
        let coordinator = NotchCoordinator()
        let entryID = UUID()
        let context = PasteRecoveryContext(
            id: UUID(),
            text: "Testing persistent paste recovery.",
            entryID: entryID,
            reason: .unconfirmed,
            clipboardHoldDeadline: Date().addingTimeInterval(10),
            isCopiedToClipboard: true
        )

        coordinator.showError("Couldn’t confirm paste", subtype: .paste)
        coordinator.setPasteRecovery(context)
        #expect(coordinator.activePasteRecovery == context)

        coordinator.markPasteRecoveryCopied()
        #expect(coordinator.activePasteRecovery?.didUserExplicitlyCopy == true)
        #expect(coordinator.activePasteRecovery?.isCopiedToClipboard == true)
        #expect(coordinator.activePasteRecovery?.clipboardHoldDeadline == nil)

        coordinator.showError("Another paste detail", subtype: .paste)
        #expect(coordinator.activePasteRecovery?.didUserExplicitlyCopy == true)

        coordinator.dismissErrorImmediately()
        #expect(coordinator.activePasteRecovery == nil)

        // Interactive model-status prompts must survive .done -> .idle transitions.
        let needsDownload = PillModelStatus(
            id: UUID(),
            kind: .needsDownload(
                modelID: "qwen3",
                modelName: "Qwen3 ASR",
                sizeLabel: "900 MB",
                duringRecording: false,
                fallback: ModelSwitchFallbackOption(id: "parakeet", name: "Parakeet v3", isLoaded: true)
            )
        )
        coordinator.setModelStatus(needsDownload)
        coordinator.setState(.done(text: "Done"))
        #expect(coordinator.activeModelStatus?.id == needsDownload.id)
        coordinator.setState(.idle)
        #expect(coordinator.activeModelStatus?.id == needsDownload.id)

        let unavailable = PillModelStatus(
            id: UUID(),
            kind: .unavailable(
                modelName: "Qwen3 ASR",
                detail: "Not enough free disk space",
                fallback: ModelSwitchFallbackOption(id: "parakeet", name: "Parakeet v3", isLoaded: true)
            )
        )
        coordinator.setModelStatus(unavailable)
        coordinator.setState(.idle)
        #expect(coordinator.activeModelStatus?.id == unavailable.id)

        // Transient model statuses clear on .done / .idle, and any status clears on .error or recording start.
        coordinator.setModelStatus(
            PillModelStatus(id: UUID(), kind: .warmingWhileListening(modelID: "m", modelName: "Parakeet Ultra"))
        )
        coordinator.setState(.done(text: "Inserted"))
        #expect(coordinator.activeModelStatus == nil)

        coordinator.setModelStatus(needsDownload)
        coordinator.setState(.recording(mode: .dictation, level: 0, elapsed: 0))
        #expect(coordinator.activeModelStatus == nil)

        coordinator.setModelStatus(unavailable)
        coordinator.showError("Model failed", subtype: .model)
        #expect(coordinator.activeModelStatus == nil)
    }

    @Test
    func pasteRecoveryContextHeadlinesSnippetsAndAccessibility() {
        let long = PasteRecoveryContext(
            id: UUID(),
            text: "   Hello   there,\n  this is a long sentence that should truncate cleanly at word boundary   ",
            entryID: nil,
            reason: .accessibilityNeeded,
            clipboardHoldDeadline: nil,
            isCopiedToClipboard: false
        )
        #expect(long.needsAccessibilitySettings)
        #expect(long.headline == "Accessibility is off")
        #expect(long.detailLine == long.previewSnippet)
        #expect(long.previewSnippet?.hasPrefix("“Hello there,") == true)
        #expect(long.previewSnippet?.hasSuffix("…”") == true)

        let expired = PasteRecoveryContext(
            id: UUID(),
            text: "Short text",
            entryID: nil,
            reason: .accessibilityExpired,
            clipboardHoldDeadline: nil,
            isCopiedToClipboard: false
        )
        #expect(expired.needsAccessibilitySettings)
        #expect(expired.headline == "Accessibility expired")
        #expect(expired.previewSnippet == "“Short text”")

        let reasons: [(PasteRecoveryContext.Reason, String, Bool)] = [
            (.unconfirmed, "Paste unconfirmed", false),
            (.couldNotPaste, "Couldn’t paste here", false),
            (.accessibilityNeeded, "Accessibility is off", true),
            (.accessibilityExpired, "Accessibility expired", true),
            (.partialDelivery, "Part may be pasted", false),
            (.pastedNotSent, "Pasted, not sent", false),
        ]
        for (reason, expectedHeadline, expectedAccessibility) in reasons {
            var item = PasteRecoveryContext(
                id: UUID(),
                text: "Hello",
                entryID: nil,
                reason: reason,
                clipboardHoldDeadline: nil,
                isCopiedToClipboard: false
            )
            #expect(item.headline == expectedHeadline)
            #expect(item.needsAccessibilitySettings == expectedAccessibility)
            #expect(item.detailLine == "“Hello”")
            item.didUserExplicitlyCopy = true
            #expect(item.headline == "Copied · Press ⌘V")
            #expect(item.detailLine == "Press ⌘V to paste")
        }
    }

    @Test
    func glassPillIssuePasteRecoveryAndBackwardCompatibility() {
        var recovery = PasteRecoveryContext(
            id: UUID(),
            text: "Meeting notes at 3pm",
            entryID: UUID(),
            reason: .accessibilityNeeded,
            clipboardHoldDeadline: nil,
            isCopiedToClipboard: false
        )
        let issue = GlassPillIssue.make(
            message: "Enable Resonant in Accessibility settings",
            subtype: .paste,
            offersRetry: false,
            pasteRecovery: recovery
        )
        #expect(issue.message == "Accessibility is off")
        #expect(issue.detail == "“Meeting notes at 3pm”")
        #expect(issue.solution == .init(label: "Copy", fix: .copyDictation, icon: "doc.on.clipboard"))
        #expect(issue.secondarySolution == .init(label: "Open Settings", fix: .standard))
        #expect(issue.showsDismiss)
        #expect(issue.staysOpen)
        #expect(issue.size.height > GlassPillMenuGeometry.rowHeight)

        recovery.didUserExplicitlyCopy = true
        let copiedIssue = GlassPillIssue.make(
            message: "Copied",
            subtype: .paste,
            offersRetry: false,
            pasteRecovery: recovery
        )
        #expect(copiedIssue.message == "Copied · Press ⌘V")
        #expect(copiedIssue.detail == "Press ⌘V to paste")
        #expect(copiedIssue.solution == .init(label: "Copied", fix: .copyDictation, icon: "checkmark"))

        // Backward compatibility when new optional parameters are nil.
        let legacyPaste = GlassPillIssue.make(
            message: "Enable Resonant in Accessibility to paste",
            subtype: .paste,
            offersRetry: false
        )
        #expect(legacyPaste.message == "Couldn’t paste here")
        #expect(legacyPaste.solution == .init(label: "Open Settings", fix: .standard))
        #expect(!legacyPaste.staysOpen)

        let legacyModel = GlassPillIssue.make(
            message: "Model not loaded",
            subtype: .model,
            offersRetry: false
        )
        #expect(legacyModel.message == "The model isn’t ready")
        #expect(legacyModel.solution == .init(label: "Open Models", fix: .standard))
    }

    @Test
    func modelSwitchPolicyFallbackPriorityAndFormatting() {
        #expect(ModelSwitchPolicy.formattedSize(bytes: 0) == "")
        #expect(ModelSwitchPolicy.formattedSize(bytes: 450_000_000) == "450 MB")
        #expect(ModelSwitchPolicy.formattedSize(bytes: 1_500_000_000) == "1.5 GB")

        let fallbackFromPreferredLoaded = ModelSwitchPolicy.bestFallback(
            from: [
                (id: "target", name: "Qwen3 ASR", isDownloaded: false, isLoaded: false),
                (id: "loadedA", name: "Parakeet v3", isDownloaded: true, isLoaded: true),
                (id: "loadedB", name: "Cohere Transcribe", isDownloaded: true, isLoaded: true),
            ],
            excluding: "target",
            preferredID: "loadedB"
        )
        #expect(fallbackFromPreferredLoaded == .init(id: "loadedB", name: "Cohere Transcribe", isLoaded: true))

        let fallbackFromAnyLoadedOverPreferredDownloaded = ModelSwitchPolicy.bestFallback(
            from: [
                (id: "target", name: "Qwen3 ASR", isDownloaded: false, isLoaded: false),
                (id: "prefDl", name: "Parakeet Ultra", isDownloaded: true, isLoaded: false),
                (id: "warm", name: "Parakeet v3", isDownloaded: true, isLoaded: true),
            ],
            excluding: "target",
            preferredID: "prefDl"
        )
        #expect(fallbackFromAnyLoadedOverPreferredDownloaded == .init(id: "warm", name: "Parakeet v3", isLoaded: true))

        let fallbackFromPreferredDownloaded = ModelSwitchPolicy.bestFallback(
            from: [
                (id: "target", name: "Qwen3 ASR", isDownloaded: false, isLoaded: false),
                (id: "dlA", name: "Parakeet v3", isDownloaded: true, isLoaded: false),
                (id: "dlB", name: "Cohere Transcribe", isDownloaded: true, isLoaded: false),
            ],
            excluding: "target",
            preferredID: "dlB"
        )
        #expect(fallbackFromPreferredDownloaded == .init(id: "dlB", name: "Cohere Transcribe", isLoaded: false))

        let noFallback = ModelSwitchPolicy.bestFallback(
            from: [(id: "target", name: "Qwen3 ASR", isDownloaded: false, isLoaded: false)],
            excluding: "target",
            preferredID: nil
        )
        #expect(noFallback == nil)
    }

    @Test
    func modelRegistryAssessSwitchAndExplicitDownloadCancellation() {
        let activeLoaded = StubTranscriber(id: "parakeet-v3", displayName: "Parakeet v3", isLoaded: true, isDownloaded: true)
        let readyOther = StubTranscriber(id: "cohere", displayName: "Cohere", isLoaded: true, isDownloaded: true)
        let downloadedCold = StubTranscriber(id: "ultra", displayName: "Parakeet Ultra", isLoaded: false, isDownloaded: true)
        let remoteHuge = StubTranscriber(
            id: "qwen",
            displayName: "Qwen3 ASR",
            isLoaded: false,
            isDownloaded: false,
            downloadSizeBytes: 1_500_000_000
        )

        var shouldFailDiskCheck = false
        let registry = ModelRegistry(
            adapters: [activeLoaded, readyOther, downloadedCold, remoteHuge],
            diskSpaceCheck: { model in
                if shouldFailDiskCheck && model.id == "qwen" {
                    throw NSError(domain: "DiskTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "Not enough free disk space (2.0 GB needed)"])
                }
            }
        )

        #expect(registry.assessSwitch(to: "parakeet-v3") == .alreadyActiveReady)
        #expect(registry.assessSwitch(to: "cohere") == .instantReady(id: "cohere", name: "Cohere"))
        #expect(
            registry.assessSwitch(to: "ultra") == .needsWarmLoad(
                id: "ultra",
                name: "Parakeet Ultra",
                fallback: .init(id: "parakeet-v3", name: "Parakeet v3", isLoaded: true)
            )
        )
        #expect(
            registry.assessSwitch(to: "qwen") == .needsDownload(
                id: "qwen",
                name: "Qwen3 ASR",
                sizeBytes: 1_500_000_000,
                sizeLabel: "1.5 GB",
                fallback: .init(id: "parakeet-v3", name: "Parakeet v3", isLoaded: true)
            )
        )

        shouldFailDiskCheck = true
        if case .insufficientDiskSpace(let id, let name, let message, let fallback) = registry.assessSwitch(to: "qwen") {
            #expect(id == "qwen")
            #expect(name == "Qwen3 ASR")
            #expect(message.contains("Not enough free disk space"))
            #expect(fallback?.id == "parakeet-v3")
        } else {
            Issue.record("Expected insufficientDiskSpace assessment")
        }

        #expect(registry.assessSwitch(to: "nonexistent") == .unknown)

        // Verify cancellingDownload lock: without cancellingDownload, active download stays pinned; with true, it switches.
        let downloadingModel = StubTranscriber(id: "dl", displayName: "Remote Model", isLoaded: false, isDownloaded: false)
        let warmFallback = StubTranscriber(id: "warm", displayName: "Warm Model", isLoaded: true, isDownloaded: true)
        let dlRegistry = ModelRegistry(adapters: [downloadingModel, warmFallback])
        dlRegistry.isDownloading = true
        dlRegistry.preparationState = .downloading(progress: 0.25)

        dlRegistry.select(id: "warm", persistSelection: false, cancellingDownload: false)
        #expect(dlRegistry.active?.id == "dl")

        dlRegistry.select(id: "warm", persistSelection: false, cancellingDownload: true)
        #expect(dlRegistry.active?.id == "warm")
        #expect(!dlRegistry.isDownloading)
    }

    @Test
    func glassPillModelOptionsAvailabilityOrderingAndDetails() {
        let models: [(id: String, name: String, status: GlassPillModelOption.Status)] = [
            (id: "remote", name: "Qwen3 ASR", status: .needsDownload(sizeLabel: "1.5 GB")),
            (id: "local", name: "Parakeet v3", status: .downloaded),
            (id: "dl", name: "Cohere", status: .downloading(0.42)),
            (id: "load", name: "Ultra", status: .loading),
        ]
        let listed = GlassPillModelOption.listedWithAvailability(
            models,
            activeID: "local",
            vendor: { SpeechModelVendor.resolve(modelID: $0) },
            limit: 4
        )
        #expect(listed.map(\.id) == ["local", "dl", "load", "remote"])
        #expect(listed.first(where: { $0.id == "local" })?.isActive == true)
        #expect(listed.first(where: { $0.id == "remote" })?.statusDetail == "↓ 1.5 GB")
        #expect(listed.first(where: { $0.id == "dl" })?.statusDetail == "42%")
        #expect(listed.first(where: { $0.id == "load" })?.statusDetail == "Loading…")
        #expect(listed.first(where: { $0.id == "local" })?.statusDetail == nil)

        // Existing filter contract must still omit undownloaded non-active models.
        let legacy = GlassPillModelOption.listed(
            [
                (id: "a", name: "A", isDownloaded: true),
                (id: "b", name: "B", isDownloaded: false),
            ],
            activeID: "a",
            vendor: { _ in .unknown }
        )
        #expect(legacy.map(\.id) == ["a"])
    }

    @Test
    func glassPillIssueMakeModelStatusCoversAllFiveCasesAndModelErrorFallbacks() {
        let fallback = ModelSwitchFallbackOption(id: "parakeet-v3", name: "Parakeet v3", isLoaded: true)

        let warming = GlassPillIssue.makeModelStatus(
            PillModelStatus(id: UUID(), kind: .warmingWhileListening(modelID: "cohere", modelName: "Cohere"))
        )
        #expect(warming.message == "Warming up Cohere…")
        #expect(!warming.staysOpen)
        #expect(!warming.showsDismiss)

        let buffering = GlassPillIssue.makeModelStatus(
            PillModelStatus(
                id: UUID(),
                kind: .bufferingAtStop(modelID: "qwen", modelName: "Qwen3 ASR", isDownloading: true, progress: 0.6, fallback: fallback)
            )
        )
        #expect(buffering.message == "Downloading Qwen3 ASR…")
        #expect(buffering.detail == "Audio saved · switch anytime")
        #expect(buffering.progress == 0.6)
        #expect(!buffering.isIndeterminateProgress)
        #expect(buffering.solution == .init(label: "Use Parakeet v3", fix: .switchModel(id: "parakeet-v3", retryPendingAudio: false)))
        #expect(buffering.staysOpen)

        let needsDlRecording = GlassPillIssue.makeModelStatus(
            PillModelStatus(
                id: UUID(),
                kind: .needsDownload(modelID: "qwen", modelName: "Qwen3 ASR", sizeLabel: "1.5 GB", duringRecording: true, fallback: fallback)
            )
        )
        #expect(needsDlRecording.solution == .init(label: "Download (1.5 GB)", fix: .downloadModel(id: "qwen"), icon: "arrow.down.circle"))
        #expect(needsDlRecording.secondarySolution == nil)
        #expect(needsDlRecording.detail == "1.5 GB · keeps recording with Parakeet v3")
        #expect(needsDlRecording.staysOpen)

        let needsDlIdle = GlassPillIssue.makeModelStatus(
            PillModelStatus(
                id: UUID(),
                kind: .needsDownload(modelID: "qwen", modelName: "Qwen3 ASR", sizeLabel: "1.5 GB", duringRecording: false, fallback: fallback)
            )
        )
        #expect(needsDlIdle.solution == .init(label: "Download", fix: .downloadModel(id: "qwen"), icon: "arrow.down.circle"))
        #expect(needsDlIdle.secondarySolution == .init(label: "Use Parakeet v3", fix: .switchModel(id: "parakeet-v3", retryPendingAudio: false)))

        let unavailable = GlassPillIssue.makeModelStatus(
            PillModelStatus(
                id: UUID(),
                kind: .unavailable(modelName: "Qwen3 ASR", detail: "Not enough free disk space", fallback: fallback)
            )
        )
        #expect(unavailable.message == "Qwen3 ASR unavailable")
        #expect(unavailable.solution == .init(label: "Use Parakeet v3", fix: .switchModel(id: "parakeet-v3", retryPendingAudio: false)))
        #expect(unavailable.staysOpen)
        #expect(unavailable.showsDismiss)

        let downloadingNext = GlassPillIssue.makeModelStatus(
            PillModelStatus(
                id: UUID(),
                kind: .downloadingForNext(
                    modelID: "qwen",
                    modelName: "Qwen3 ASR",
                    isLoading: false,
                    progress: 0.35,
                    currentModelName: "Parakeet v3"
                )
            )
        )
        #expect(downloadingNext.message == "Downloading Qwen3 ASR for next")
        #expect(downloadingNext.detail == "Continuing with Parakeet v3")
        #expect(downloadingNext.progress == 0.35)
        #expect(!downloadingNext.isIndeterminateProgress)
        #expect(!downloadingNext.staysOpen)

        let loadingNext = GlassPillIssue.makeModelStatus(
            PillModelStatus(
                id: UUID(),
                kind: .downloadingForNext(
                    modelID: "qwen",
                    modelName: "Qwen3 ASR",
                    isLoading: true,
                    progress: nil,
                    currentModelName: "Parakeet v3"
                )
            )
        )
        #expect(loadingNext.message == "Loading Qwen3 ASR for next")
        #expect(loadingNext.detail == "Continuing with Parakeet v3")
        #expect(loadingNext.progress == nil)
        #expect(loadingNext.isIndeterminateProgress)
        #expect(!loadingNext.staysOpen)

        // Error-card model issues offer fallback + retry or download confirmation.
        let modelErrorWithRetry = GlassPillIssue.make(
            message: "Model failed to transcribe",
            subtype: .model,
            offersRetry: true,
            fallbackModel: fallback
        )
        #expect(modelErrorWithRetry.solution == .init(label: "Use Parakeet v3", fix: .switchModel(id: "parakeet-v3", retryPendingAudio: true)))
        #expect(modelErrorWithRetry.secondarySolution == .init(label: "Try again", fix: .retry))
    }

    @Test
    func dictationManagerRetainsWarmFallbackAndSwitchesOnStopWait() async throws {
        let warm = StubTranscriber(id: "warm", displayName: "Parakeet v3", isLoaded: true, isDownloaded: true, transcript: "from warm fallback")
        let cold = StubTranscriber(id: "cold", displayName: "Cohere", isLoaded: false, isDownloaded: true, transcript: "from cold")
        let registry = ModelRegistry(adapters: [warm, cold])
        let dictationManager = DictationManager(
            audioRecorder: AudioRecorder(),
            modelRegistry: registry,
            postProcessor: PostProcessor(dictionaryStore: DictionaryStore()),
            contextExtractor: ContextExtractor(),
            canonicalAudioLoader: { _ in [Float](repeating: 0.2, count: 16_000) }
        )

        dictationManager.setCaptureModelForTesting(warm)
        #expect(dictationManager.currentCaptureModelID == "warm")
        #expect(dictationManager.currentFallbackModelOption == nil)

        dictationManager.switchCaptureModelIfRecording(to: cold)
        #expect(dictationManager.currentCaptureModelID == "cold")
        #expect(dictationManager.currentFallbackModelOption == .init(id: "warm", name: "Parakeet v3", isLoaded: true))

        // Registry switch must not unload the warm fallback while retained by DictationManager.
        registry.select(id: "cold", persistSelection: false)
        #expect(warm.isLoaded)

        // Switching back preserves cold as downloaded fallback if needed, and releasing clears both.
        dictationManager.switchCaptureModelIfRecording(to: warm)
        #expect(dictationManager.currentCaptureModelID == "warm")
        dictationManager.releaseCaptureModelForTesting()
        #expect(dictationManager.currentCaptureModelID == nil)
        #expect(dictationManager.currentFallbackModelOption == nil)
        #expect(!warm.isLoaded)

        // Now verify stop-wait fallback request wakes and completes on `warm`.
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pill-fallback-test-\(UUID().uuidString).wav")
        try Self.writeSilentWAV(to: tempURL, sampleCount: 16_000)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        try await warm.load()
        #expect(warm.isLoaded)
        registry.retainForUse(warm)
        defer { registry.releaseAfterUse(warm) }
        registry.select(id: "cold", persistSelection: false)
        registry.preparationState = .loading
        registry.isDownloading = true

        var didEnterWait = false
        let result = try await dictationManager.retryTranscribeRecordedClip(
            at: tempURL,
            duration: 1.0,
            targetApplication: nil,
            onModelWaitBegan: {
                didEnterWait = true
                dictationManager.requestFallbackTranscriber(id: "warm")
            }
        )
        #expect(didEnterWait)
        #expect(result.rawTranscript == "from warm fallback")
    }

    @Test
    func cursorPasteHintControllerDefaultsAndGeometry() {
        let controller = CursorPasteHintController()
        #expect(controller.surfaceStyleProvider == nil)

        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = CursorPasteHintController.hintOrigin(
            mouseLocation: CGPoint(x: 300, y: 400),
            hintSize: CGSize(width: 72, height: 30),
            screenFrame: screen
        )
        #expect(origin.x == 300 + CursorPasteHintController.cursorOffset.x)
        #expect(origin.y == 400 + CursorPasteHintController.cursorOffset.y - 30)
    }

    private static func writeSilentWAV(to url: URL, sampleCount: Int) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount)) else {
            throw NSError(domain: "TestWAV", code: 1)
        }
        buffer.frameLength = AVAudioFrameCount(sampleCount)
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
}

private final class StubTranscriber: Transcriber, @unchecked Sendable {
    let id: String
    let displayName: String
    let description = "stub"
    var isLoaded: Bool
    var isDownloaded: Bool
    let requiresDownload: Bool
    let downloadSizeBytes: Int64
    let modelURL: URL? = nil
    let supportedLanguageCodes: Set<String> = []
    let supportsAutoLanguageDetection = true
    var transcript: String

    init(
        id: String,
        displayName: String,
        isLoaded: Bool,
        isDownloaded: Bool,
        downloadSizeBytes: Int64 = 0,
        transcript: String = "ok"
    ) {
        self.id = id
        self.displayName = displayName
        self.isLoaded = isLoaded
        self.isDownloaded = isDownloaded
        self.requiresDownload = !isDownloaded
        self.downloadSizeBytes = downloadSizeBytes
        self.transcript = transcript
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        isDownloaded = true
    }

    func load() async throws {
        isLoaded = true
    }

    func transcribe(audioURL: URL, language: String?) async throws -> String {
        transcript
    }

    func transcribe(audioSamples: [Float], language: String?) async throws -> String {
        transcript
    }

    func unload() {
        isLoaded = false
    }

    func purgeDownloadedModel() {
        isDownloaded = false
        isLoaded = false
    }
}
