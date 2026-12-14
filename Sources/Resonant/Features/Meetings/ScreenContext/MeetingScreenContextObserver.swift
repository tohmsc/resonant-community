import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import ScreenCaptureKit
import Vision

/// Periodically monitors active conferencing windows on macOS 14+ using ScreenCaptureKit,
/// AX share cues, Apple Vision OCR, and optional Vision AI summaries.
@MainActor
final class MeetingScreenContextObserver {
    static var isAuthorized: Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    static func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    struct CaptureNowOutcome: Sendable {
        var ok: Bool
        var scene: MeetingScreenScene?
        var error: String?
    }

    struct CandidateWindow: Equatable, Sendable {
        let id: CGWindowID
        let pid: pid_t
        let bundleID: String
        let appName: String
        let title: String
        let frame: CGRect
        let isOnScreen: Bool
    }

    static func selectVerifiedCallWindow(
        candidates: [CandidateWindow],
        ownBundleID: String?,
        detectedApp: MeetingApp?,
        browserURL: String?
    ) -> CandidateWindow? {
        var best: (score: Int, candidate: CandidateWindow)?
        for win in candidates {
            guard win.isOnScreen,
                  win.frame.width >= 320,
                  win.frame.height >= 240 else {
                continue
            }
            if let ownBundleID, win.bundleID == ownBundleID {
                continue
            }

            let trimmedTitle = win.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerTitle = trimmedTitle.lowercased()
            let lowerBundle = win.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            let platform = MeetingActiveSpeakerParser.platform(
                bundleID: win.bundleID,
                windowTitle: trimmedTitle,
                browserURL: browserURL
            )
            let isParserVerified: Bool
            if let platform {
                isParserVerified = MeetingActiveSpeakerParser.isVerifiedCallWindow(
                    title: trimmedTitle,
                    bundleID: win.bundleID,
                    platform: platform,
                    browserURL: browserURL
                )
            } else {
                isParserVerified = false
            }
            let isZoomShareWindow = lowerBundle == "us.zoom.xos" && lowerTitle.contains("zoom sharing")
            guard isParserVerified || isZoomShareWindow else { continue }

            var score = 10
            if let detected = detectedApp {
                let matchesBundle = !detected.bundleID.isEmpty
                    && win.bundleID.caseInsensitiveCompare(detected.bundleID) == .orderedSame
                let matchesName = detected.bundleID.isEmpty
                    && !detected.name.isEmpty
                    && win.appName.lowercased().contains(detected.name.lowercased())
                guard matchesBundle || matchesName else { continue }
                score += matchesBundle ? 120 : 90
            }
            if lowerTitle.contains("zoom sharing")
                || lowerTitle.contains("screen share")
                || lowerTitle.contains("presenting") {
                score += 50
            }
            score += min(30, Int((win.frame.width * win.frame.height) / 100_000))

            if let currentBest = best {
                if score > currentBest.score {
                    best = (score, win)
                }
            } else {
                best = (score, win)
            }
        }
        return best?.candidate
    }

    private let sessionID: UUID
    private let settingsManager: SettingsManager
    private let appSupportRoot: URL
    private let elapsedProvider: @MainActor () -> Double
    private let detectedAppProvider: @MainActor () -> MeetingApp?
    private let browserURLProvider: @MainActor () -> String?
    private let ocrProvider: @Sendable (CGImage) async -> [OcrTextLine]
    private let onScenesUpdated: @MainActor ([MeetingScreenScene], Bool, String?) -> Void

    private var tracker = ScreenSceneTracker()
    private var pollTask: Task<Void, Never>?
    private var enrichmentTasks: [UUID: Task<Void, Never>] = [:]
    private var writtenThumbnailSceneIDs: Set<String> = []
    private var paused = false
    private var userPaused = false
    private var stopped = false
    private var generation: UInt64 = 0
    private var autoCaptureGeneration: UInt64 = 0
    private var shareActive = false
    private var sharePresenter: String?

    init(
        sessionID: UUID,
        settingsManager: SettingsManager,
        appSupportRoot: URL = AppSupportPaths.resonantRoot(),
        elapsedProvider: @escaping @MainActor () -> Double,
        detectedAppProvider: @escaping @MainActor () -> MeetingApp?,
        browserURLProvider: @escaping @MainActor () -> String? = { nil },
        ocrProvider: @escaping @Sendable (CGImage) async -> [OcrTextLine] = { await MeetingScreenContextObserver.recognizeTextVision(cgImage: $0) },
        onScenesUpdated: @escaping @MainActor ([MeetingScreenScene], Bool, String?) -> Void
    ) {
        self.sessionID = sessionID
        self.settingsManager = settingsManager
        self.appSupportRoot = appSupportRoot
        self.elapsedProvider = elapsedProvider
        self.detectedAppProvider = detectedAppProvider
        self.browserURLProvider = browserURLProvider
        self.ocrProvider = ocrProvider
        self.onScenesUpdated = onScenesUpdated
    }

    func start() {
        stopPollingOnly()
        stopped = false
        generation &+= 1
        autoCaptureGeneration &+= 1
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(1200))
                } catch {
                    break
                }
                guard let self, !Task.isCancelled, !self.stopped else { break }
                await self.tickOnce()
            }
        }
    }

    func setPaused(_ isPaused: Bool) {
        paused = isPaused
        if isPaused {
            autoCaptureGeneration &+= 1
            tracker.endActiveInterval(atOffset: elapsedProvider())
        }
    }

    func setUserPaused(_ isPaused: Bool) {
        userPaused = isPaused
        if isPaused {
            autoCaptureGeneration &+= 1
            tracker.endActiveInterval(atOffset: elapsedProvider())
        }
    }

    func stopAndSnapshot(finalElapsedSeconds: Double) -> [MeetingScreenScene] {
        stopped = true
        generation &+= 1
        autoCaptureGeneration &+= 1
        stopPollingOnly()
        cancelEnrichmentTasks()
        tracker.finalizeDwell(finalOffsetSeconds: finalElapsedSeconds)
        return tracker.scenes
    }

    func discardAndCleanup(deleteSessionDirectory: Bool) {
        stopped = true
        generation &+= 1
        autoCaptureGeneration &+= 1
        stopPollingOnly()
        cancelEnrichmentTasks()
        let meetingKey = sessionID.uuidString.lowercased()
        if deleteSessionDirectory {
            MeetingScreenThumbnailStore.deleteSessionDirectory(
                meetingID: meetingKey,
                appSupportRoot: appSupportRoot
            )
        } else {
            for sceneID in writtenThumbnailSceneIDs {
                MeetingScreenThumbnailStore.deleteThumbnail(
                    meetingID: meetingKey,
                    sceneID: sceneID,
                    appSupportRoot: appSupportRoot
                )
            }
        }
        writtenThumbnailSceneIDs.removeAll()
        tracker = ScreenSceneTracker()
    }

    private func stopPollingOnly() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func cancelEnrichmentTasks() {
        for task in enrichmentTasks.values {
            task.cancel()
        }
        enrichmentTasks.removeAll()
    }

    func captureNow(label: String?) async -> CaptureNowOutcome {
        let startGeneration = generation
        guard !stopped else {
            return CaptureNowOutcome(ok: false, scene: nil, error: "Meeting recording has stopped.")
        }
        guard Self.isAuthorized else {
            return CaptureNowOutcome(
                ok: false,
                scene: nil,
                error: "Screen Recording permission is needed in System Settings."
            )
        }
        let detectedApp = detectedAppProvider()
        let browserURL = browserURLProvider()
        guard let target = await findTargetCallWindow(detectedApp: detectedApp, browserURL: browserURL) else {
            return CaptureNowOutcome(
                ok: false,
                scene: nil,
                error: "No active meeting window found to capture."
            )
        }
        guard !stopped, generation == startGeneration else {
            return CaptureNowOutcome(ok: false, scene: nil, error: "Meeting recording has stopped.")
        }
        guard let image = await captureWindowImage(target.window) else {
            return CaptureNowOutcome(
                ok: false,
                scene: nil,
                error: "Unable to capture the meeting window."
            )
        }
        guard !stopped, generation == startGeneration else {
            return CaptureNowOutcome(ok: false, scene: nil, error: "Meeting recording has stopped.")
        }
        guard let fp = MeetingScreenContextAnalyzer.computeFrameFingerprint(cgImage: image) else {
            return CaptureNowOutcome(
                ok: false,
                scene: nil,
                error: "Captured frame could not be analyzed."
            )
        }

        let uiTexts = await Self.readAXLabels(
            pid: target.pid,
            windowTitle: target.title,
            windowFrame: target.frame,
            maxNodes: 80,
            maxDepth: 6
        )
        guard !stopped, generation == startGeneration else {
            return CaptureNowOutcome(ok: false, scene: nil, error: "Meeting recording has stopped.")
        }

        let offset = elapsedProvider()
        let cue = MeetingScreenContextAnalyzer.parseShareCue(
            appName: target.appName,
            windowTitle: target.title,
            uiTexts: uiTexts
        )

        let outcome = tracker.observeFrame(
            fingerprint: fp,
            offsetSeconds: offset,
            cue: cue,
            captureSource: .manual,
            windowTitle: target.title,
            immediate: true
        )
        guard case .readyToAnalyze(let candidate) = outcome else {
            return CaptureNowOutcome(ok: false, scene: nil, error: "No visual scene produced.")
        }

        guard let scene = await analyzeAndCommitCandidate(
            candidate,
            cgImage: image,
            customTitle: label,
            forceVisualWhenEnabled: true,
            expectedGeneration: startGeneration,
            expectedAutoGeneration: nil
        ), !stopped, generation == startGeneration else {
            return CaptureNowOutcome(ok: false, scene: nil, error: "Meeting recording has stopped.")
        }
        shareActive = cue.isSharing || shareActive
        if let p = cue.presenter {
            sharePresenter = p
        }
        onScenesUpdated(tracker.scenes, shareActive, sharePresenter)
        return CaptureNowOutcome(ok: true, scene: scene, error: nil)
    }

    private func isAutomaticCaptureValid(sessionGeneration: UInt64, autoGeneration: UInt64) -> Bool {
        !stopped && !paused && !userPaused && generation == sessionGeneration && autoCaptureGeneration == autoGeneration
    }

    func processAutomaticCandidate(
        _ candidate: PendingSceneCandidate,
        cgImage: CGImage
    ) async -> MeetingScreenScene? {
        await processAutomaticCandidate(
            candidate,
            cgImage: cgImage,
            sessionGeneration: generation,
            autoGeneration: autoCaptureGeneration
        )
    }

    private func processAutomaticCandidate(
        _ candidate: PendingSceneCandidate,
        cgImage: CGImage,
        sessionGeneration: UInt64,
        autoGeneration: UInt64
    ) async -> MeetingScreenScene? {
        guard isAutomaticCaptureValid(sessionGeneration: sessionGeneration, autoGeneration: autoGeneration) else {
            return nil
        }
        guard let scene = await analyzeAndCommitCandidate(
            candidate,
            cgImage: cgImage,
            customTitle: nil,
            forceVisualWhenEnabled: false,
            expectedGeneration: sessionGeneration,
            expectedAutoGeneration: autoGeneration
        ) else {
            return nil
        }
        guard isAutomaticCaptureValid(sessionGeneration: sessionGeneration, autoGeneration: autoGeneration) else {
            return nil
        }
        onScenesUpdated(tracker.scenes, shareActive, sharePresenter)
        return scene
    }

    private func tickOnce() async {
        let startGeneration = generation
        let startAutoGeneration = autoCaptureGeneration
        guard !stopped, !paused, !userPaused else { return }
        guard settingsManager.meetingScreenContextEnabled else {
            tracker.endActiveInterval(atOffset: elapsedProvider())
            if shareActive || sharePresenter != nil {
                shareActive = false
                sharePresenter = nil
                onScenesUpdated(tracker.scenes, false, nil)
            }
            return
        }
        guard Self.isAuthorized else { return }

        let detectedApp = detectedAppProvider()
        let browserURL = browserURLProvider()
        guard let target = await findTargetCallWindow(detectedApp: detectedApp, browserURL: browserURL) else {
            guard !stopped, generation == startGeneration else { return }
            tracker.endActiveInterval(atOffset: elapsedProvider())
            if shareActive || sharePresenter != nil {
                shareActive = false
                sharePresenter = nil
                onScenesUpdated(tracker.scenes, false, nil)
            }
            return
        }
        guard isAutomaticCaptureValid(sessionGeneration: startGeneration, autoGeneration: startAutoGeneration) else { return }

        let uiTexts = await Self.readAXLabels(
            pid: target.pid,
            windowTitle: target.title,
            windowFrame: target.frame,
            maxNodes: 80,
            maxDepth: 6
        )
        guard isAutomaticCaptureValid(sessionGeneration: startGeneration, autoGeneration: startAutoGeneration) else { return }

        let cue = MeetingScreenContextAnalyzer.parseShareCue(
            appName: target.appName,
            windowTitle: target.title,
            uiTexts: uiTexts
        )
        if shareActive != cue.isSharing || sharePresenter != cue.presenter {
            shareActive = cue.isSharing
            sharePresenter = cue.presenter
            onScenesUpdated(tracker.scenes, shareActive, sharePresenter)
        }

        let mode = ScreenContextMode.fromWire(settingsManager.meetingScreenContextMode)
        let shouldAutoCapture: Bool
        switch mode {
        case .manual:
            shouldAutoCapture = false
        case .remoteOnly:
            shouldAutoCapture = cue.isSharing && !cue.isLocalShare
        case .autoShare:
            shouldAutoCapture = cue.isSharing
        case .callWindow:
            shouldAutoCapture = true
        }
        guard shouldAutoCapture else {
            tracker.endActiveInterval(atOffset: elapsedProvider())
            return
        }

        guard let image = await captureWindowImage(target.window) else { return }
        guard isAutomaticCaptureValid(sessionGeneration: startGeneration, autoGeneration: startAutoGeneration) else { return }
        guard !MeetingScreenContextAnalyzer.isFrameBlank(cgImage: image),
              let fp = MeetingScreenContextAnalyzer.computeFrameFingerprint(cgImage: image) else {
            return
        }

        let captureSource: ScreenCaptureSource
        if cue.isSharing {
            captureSource = cue.isLocalShare ? .localShare : .remoteShare
        } else {
            captureSource = .windowCapture
        }

        let offset = elapsedProvider()
        switch tracker.observeFrame(
            fingerprint: fp,
            offsetSeconds: offset,
            cue: cue,
            captureSource: captureSource,
            windowTitle: target.title,
            immediate: false
        ) {
        case .unchangedExtended:
            onScenesUpdated(tracker.scenes, shareActive, sharePresenter)
        case .pendingStabilize:
            break
        case .readyToAnalyze(let candidate):
            _ = await processAutomaticCandidate(
                candidate,
                cgImage: image,
                sessionGeneration: startGeneration,
                autoGeneration: startAutoGeneration
            )
        }
    }

    private func analyzeAndCommitCandidate(
        _ candidate: PendingSceneCandidate,
        cgImage: CGImage,
        customTitle: String?,
        forceVisualWhenEnabled: Bool,
        expectedGeneration: UInt64,
        expectedAutoGeneration: UInt64?
    ) async -> MeetingScreenScene? {
        let ocrLines = await ocrProvider(cgImage)
        guard !stopped, generation == expectedGeneration else { return nil }
        if let expectedAutoGeneration,
           !isAutomaticCaptureValid(sessionGeneration: expectedGeneration, autoGeneration: expectedAutoGeneration) {
            return nil
        }

        var analysis = MeetingScreenContextAnalyzer.analyzeScreenLines(
            ocrLines,
            windowTitle: candidate.windowTitle,
            visualComplexity: candidate.fingerprint.visualComplexity
        )
        if let custom = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            analysis.title = custom
        }

        let saveThumb = settingsManager.meetingScreenContextSaveThumbnails && !settingsManager.hipaaMode
        let thumbData: Data? = saveThumb
            ? MeetingScreenContextAnalyzer.resizeAndEncodePNG(cgImage: cgImage, maxWidth: 1280)
            : nil

        guard !stopped, generation == expectedGeneration else { return nil }
        if let expectedAutoGeneration,
           !isAutomaticCaptureValid(sessionGeneration: expectedGeneration, autoGeneration: expectedAutoGeneration) {
            return nil
        }
        var (scene, _) = tracker.commitAnalyzed(
            offsetSeconds: candidate.capturedAtSeconds,
            cue: candidate.cue,
            captureSource: candidate.captureSource,
            analysis: analysis,
            changeScore: candidate.changeScore,
            hasThumbnail: thumbData != nil
        )
        if let thumbData {
            let saved = MeetingScreenThumbnailStore.savePNG(
                thumbData,
                meetingID: sessionID.uuidString.lowercased(),
                sceneID: scene.id,
                appSupportRoot: appSupportRoot
            )
            if saved {
                writtenThumbnailSceneIDs.insert(scene.id)
            } else {
                scene.hasThumbnail = false
                tracker.updateSceneMetadata(
                    id: scene.id,
                    visualSummary: scene.visualSummary,
                    kind: scene.kind,
                    keyPoints: scene.keyPoints,
                    hasThumbnail: false
                )
            }
        }

        scheduleVisualEnrichmentIfNeeded(
            sceneID: scene.id,
            initialAnalysis: analysis,
            candidate: candidate,
            cgImage: cgImage,
            forceVisualWhenEnabled: forceVisualWhenEnabled,
            expectedGeneration: expectedGeneration
        )
        return scene
    }

    private func scheduleVisualEnrichmentIfNeeded(
        sceneID: String,
        initialAnalysis: ScreenFrameAnalysis,
        candidate: PendingSceneCandidate,
        cgImage: CGImage,
        forceVisualWhenEnabled: Bool,
        expectedGeneration: UInt64
    ) {
        guard !stopped,
              generation == expectedGeneration,
              !settingsManager.hipaaMode,
              settingsManager.aiProcessingModeEnum != .offline,
              enrichmentTasks.count < 2 else {
            return
        }
        let visualMode = ScreenContextVisualAIMode.fromWire(settingsManager.meetingScreenContextVisualAI)
        let wantVision: Bool
        if forceVisualWhenEnabled {
            wantVision = visualMode != .off
        } else {
            wantVision = MeetingScreenContextAnalyzer.shouldRequestVisualAI(
                mode: visualMode,
                kind: initialAnalysis.kind,
                visualComplexity: initialAnalysis.visualComplexity,
                ocrText: initialAnalysis.ocrText
            )
        }
        guard wantVision,
              let pngData = MeetingScreenContextAnalyzer.resizeAndEncodePNG(cgImage: cgImage, maxWidth: 1024) else {
            return
        }

        let taskID = UUID()
        let sys = "You analyze shared meeting screens. Respond ONLY with a compact JSON object having keys: visualSummary (string, 1-2 sentences explaining charts/diagrams/UI/code without repeating window chrome), kind (slide|code|document|spreadsheet|diagram|dashboard|browser|terminal|screen), and keyPoints (array of up to 4 concise concrete bullets)."
        let prompt = "Window: \(candidate.windowTitle)\nPresenter: \(candidate.cue.presenter ?? "Unknown")\nClassification: \(initialAnalysis.kind.displayLabel)\nOCR:\n\(String(initialAnalysis.ocrText.prefix(1200)))"
        let imageBase64 = pngData.base64EncodedString()

        enrichmentTasks[taskID] = Task { @MainActor [weak self] in
            defer {
                self?.enrichmentTasks.removeValue(forKey: taskID)
            }
            guard let self,
                  !Task.isCancelled,
                  !self.stopped,
                  self.generation == expectedGeneration,
                  !self.settingsManager.hipaaMode,
                  self.settingsManager.aiProcessingModeEnum != .offline else {
                return
            }
            guard let aiReply = await AIEngineService.completeWithImage(
                system: sys,
                user: prompt,
                imageBase64: imageBase64,
                mimeType: "image/png",
                task: .meetingNotes,
                settings: self.settingsManager,
                maxTokens: 450
            ) else {
                return
            }
            guard !Task.isCancelled,
                  !self.stopped,
                  self.generation == expectedGeneration,
                  let parsed = MeetingScreenContextAnalyzer.parseVisionAIResponse(aiReply.text),
                  let currentScene = self.tracker.scenes.first(where: { $0.id == sceneID }) else {
                return
            }
            var mergedKeyPoints = currentScene.keyPoints
            for point in parsed.keyPoints where !mergedKeyPoints.contains(point) {
                if mergedKeyPoints.count < 4 {
                    mergedKeyPoints.append(point)
                }
            }
            self.tracker.updateSceneMetadata(
                id: sceneID,
                visualSummary: parsed.visualSummary,
                kind: parsed.kind ?? currentScene.kind,
                keyPoints: mergedKeyPoints,
                hasThumbnail: currentScene.hasThumbnail
            )
            self.onScenesUpdated(self.tracker.scenes, self.shareActive, self.sharePresenter)
        }
    }

    private struct WindowTarget {
        let window: SCWindow
        let pid: pid_t
        let title: String
        let appName: String
        let frame: CGRect
    }

    private func findTargetCallWindow(
        detectedApp: MeetingApp?,
        browserURL: String?
    ) async -> WindowTarget? {
        let ownBundleID = Bundle.main.bundleIdentifier
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            var windowsByID: [CGWindowID: SCWindow] = [:]
            var candidates: [CandidateWindow] = []
            for win in content.windows {
                guard let app = win.owningApplication else { continue }
                let trimmedTitle = (win.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                windowsByID[win.windowID] = win
                candidates.append(
                    CandidateWindow(
                        id: win.windowID,
                        pid: app.processID,
                        bundleID: app.bundleIdentifier,
                        appName: app.applicationName,
                        title: trimmedTitle,
                        frame: win.frame,
                        isOnScreen: win.isOnScreen
                    )
                )
            }
            guard let chosen = Self.selectVerifiedCallWindow(
                candidates: candidates,
                ownBundleID: ownBundleID,
                detectedApp: detectedApp,
                browserURL: browserURL
            ), let window = windowsByID[chosen.id] else {
                return nil
            }
            return WindowTarget(
                window: window,
                pid: chosen.pid,
                title: chosen.title,
                appName: chosen.appName,
                frame: chosen.frame
            )
        } catch {
            return nil
        }
    }

    private func captureWindowImage(_ window: SCWindow) async -> CGImage? {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.showsCursor = false
        config.scalesToFit = false
        do {
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            return nil
        }
    }

    nonisolated static func recognizeTextVision(cgImage: CGImage) async -> [OcrTextLine] {
        await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
            } catch {
                return []
            }
            let observations = request.results ?? []
            var lines: [OcrTextLine] = []
            for obs in observations {
                guard let candidate = obs.topCandidates(1).first else { continue }
                let trimmed = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let box = obs.boundingBox
                let yTop = max(0.0, min(1.0, 1.0 - Double(box.maxY)))
                lines.append(
                    OcrTextLine(
                        text: trimmed,
                        xNorm: max(0.0, min(1.0, Double(box.minX))),
                        yNorm: yTop,
                        heightNorm: max(0.0, min(1.0, Double(box.height)))
                    )
                )
            }
            return lines
        }.value
    }

    private nonisolated static func readAXLabels(
        pid: pid_t,
        windowTitle: String,
        windowFrame: CGRect,
        maxNodes: Int,
        maxDepth: Int
    ) async -> [String] {
        await Task.detached(priority: .utility) {
            guard AXIsProcessTrusted() else { return [] }
            let deadline = DispatchTime.now().uptimeNanoseconds + 120_000_000
            let timeoutSeconds: Float = 0.08
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, timeoutSeconds)

            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let windows = windowsRef as? [AXUIElement] else {
                return []
            }

            let targetTitle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var bestTitleMatch: (element: AXUIElement, distance: CGFloat)?
            var bestFrameMatch: (element: AXUIElement, distance: CGFloat)?

            for win in windows.prefix(12) {
                guard !Task.isCancelled, DispatchTime.now().uptimeNanoseconds <= deadline else { break }
                AXUIElementSetMessagingTimeout(win, timeoutSeconds)
                let axTitle = copyAXString(win, kAXTitleAttribute as CFString)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() ?? ""
                let distance = axWindowFrame(win).map { frameDistance($0, windowFrame) }
                if !targetTitle.isEmpty {
                    if axTitle == targetTitle, (distance ?? 0) <= 48 {
                        let d = distance ?? 0
                        if let current = bestTitleMatch {
                            if d < current.distance {
                                bestTitleMatch = (win, d)
                            }
                        } else {
                            bestTitleMatch = (win, d)
                        }
                    }
                } else if let d = distance, d <= 48 {
                    if let current = bestFrameMatch {
                        if d < current.distance {
                            bestFrameMatch = (win, d)
                        }
                    } else {
                        bestFrameMatch = (win, d)
                    }
                }
            }

            guard let rootElement = bestTitleMatch?.element ?? bestFrameMatch?.element else {
                return []
            }

            var labels: [String] = []
            var queue: [(AXUIElement, Int)] = [(rootElement, 0)]
            var index = 0
            var visited = 0

            while index < queue.count, visited < maxNodes {
                guard !Task.isCancelled, DispatchTime.now().uptimeNanoseconds <= deadline else { break }
                let (element, depth) = queue[index]
                index += 1
                visited += 1
                AXUIElementSetMessagingTimeout(element, timeoutSeconds)

                if isAXHidden(element) { continue }
                let role = copyAXString(element, kAXRoleAttribute as CFString) ?? ""
                if MeetingActiveSpeakerParser.isEditableControlRole(role) { continue }

                if role != "AXWebArea" {
                    for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
                        if let text = copyAXString(element, attr as CFString) {
                            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !clean.isEmpty && clean.count <= 140 {
                                labels.append(clean)
                            }
                        }
                    }
                }

                guard depth < maxDepth else { continue }
                var childrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                   let children = childrenRef as? [AXUIElement] {
                    for child in children.prefix(24) {
                        queue.append((child, depth + 1))
                    }
                }
            }
            return labels
        }.value
    }

    private nonisolated static func copyAXString(_ element: AXUIElement, _ attribute: CFString) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &val) == .success else { return nil }
        return val as? String
    }

    private nonisolated static func isAXHidden(_ element: AXUIElement) -> Bool {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXHidden" as CFString, &val) == .success,
              let flag = val as? NSNumber else {
            return false
        }
        return flag.boolValue
    }

    private nonisolated static func axWindowFrame(_ element: AXUIElement) -> CGRect? {
        guard let pos = AXGeometry.point(element, kAXPositionAttribute as CFString),
              let sz = AXGeometry.size(element, kAXSizeAttribute as CFString) else {
            return nil
        }
        return CGRect(origin: pos, size: sz)
    }

    private nonisolated static func frameDistance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(
            abs(a.origin.x - b.origin.x),
            abs(a.origin.y - b.origin.y),
            abs(a.size.width - b.size.width),
            abs(a.size.height - b.size.height)
        )
    }
}
