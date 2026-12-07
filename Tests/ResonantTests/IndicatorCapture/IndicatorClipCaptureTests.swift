import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Resonant

/// Films the indicator clips for Settings › Indicators: the shipping indicator
/// views, on screen through the window server so Liquid Glass and HUD materials
/// composite as they do on a desktop, driven through `IndicatorClipScenarios`
/// in real time. Writes 4 x 3 grid sheets of frames plus a JSON description per
/// clip and theme; `scripts/indicator_clips/encode.py` slices them into GIFs.
///
/// Runs only with `RESONANT_INDICATOR_CAPTURE_DIR` set (use
/// `scripts/indicator_clips/capture.sh`), so `swift test` in CI never touches
/// the screen. `RESONANT_INDICATOR_CAPTURE_ONLY` (clip ids, comma separated) and
/// `RESONANT_INDICATOR_CAPTURE_THEMES` (`dark,light`) narrow a run.
@MainActor
final class IndicatorClipCaptureTests: XCTestCase {
    static let directoryKey = "RESONANT_INDICATOR_CAPTURE_DIR"
    static let onlyKey = "RESONANT_INDICATOR_CAPTURE_ONLY"
    static let themesKey = "RESONANT_INDICATOR_CAPTURE_THEMES"
    static let sheetColumns = 4
    static let sheetRows = 3

    // MARK: - Always runs: the scenes are well formed

    func testScenariosAreWellFormed() {
        let all = IndicatorClipScenarios.all
        XCTAssertEqual(Set(all.map(\.id)).count, all.count, "clip ids are unique")
        XCTAssertEqual(
            IndicatorClipScenarios.glassPill.map(\.id),
            ["idle", "listening", "hands-free", "live-words", "hover-models", "hover-mode", "working", "error-fix", "meeting", "meeting-hover"]
        )
        XCTAssertTrue(IndicatorClipScenarios.glassPill.allSatisfy { !$0.labs && $0.surface == .glassPill })
        XCTAssertTrue(IndicatorClipScenarios.labs.allSatisfy(\.labs))
        for scenario in all {
            XCTAssertGreaterThan(scenario.duration, 0, scenario.id)
            XCTAssertLessThanOrEqual(scenario.duration, 5, "\(scenario.id): a GIF this long breaks the size budget")
            XCTAssertGreaterThanOrEqual(scenario.poster, 0, scenario.id)
            XCTAssertLessThan(scenario.poster, scenario.duration, "\(scenario.id): the poster is a filmed frame")
            XCTAssertEqual(scenario.steps.map(\.at), scenario.steps.map(\.at).sorted(), "\(scenario.id): steps run in order")
            XCTAssertFalse(scenario.label.isEmpty || scenario.caption.isEmpty || scenario.alt.isEmpty, scenario.id)
            XCTAssertTrue(scenario.stage.width.truncatingRemainder(dividingBy: 2) == 0 && scenario.stage.height.truncatingRemainder(dividingBy: 2) == 0, scenario.id)
        }
        for text in all.flatMap({ [$0.label, $0.caption, $0.alt] }) {
            XCTAssertFalse(text.lowercased().contains("sparkle") || text.lowercased().contains("star "), text)
        }
        XCTAssertNil(all.first { IndicatorClipScenarios.uncaptured[$0.id] != nil }, "an uncaptured clip is not also filmed")
    }

    func testVoiceIsDeterministicAndInRange() {
        for voice in [IndicatorClipVoice.speaking, .meeting] {
            for i in 0..<200 {
                let t = Double(i) * IndicatorClipScenarios.frameInterval
                let a = IndicatorClipScenarios.voiceLevel(voice, at: t)
                XCTAssertEqual(a.mic, IndicatorClipScenarios.voiceLevel(voice, at: t).mic)
                XCTAssertTrue((0...1).contains(a.mic) && (0...1).contains(a.system))
            }
        }
        XCTAssertEqual(IndicatorClipScenarios.voiceLevel(.silent, at: 1).mic, 0)
    }

    // MARK: - Filming

    func testCaptureIndicatorClips() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let directory = env[Self.directoryKey], !directory.isEmpty else {
            throw XCTSkip("Set \(Self.directoryKey) to film the indicator clips (scripts/indicator_clips/capture.sh).")
        }
        guard let screen = NSScreen.screens.first else { throw XCTSkip("no screen to film on") }
        guard Self.windowImage != nil else { throw XCTSkip("CGWindowListCreateImage is not available") }

        let outputURL = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)
        let only = Set((env[Self.onlyKey] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        let themes = (env[Self.themesKey] ?? "").split(separator: ",").compactMap { IndicatorClipTheme(rawValue: $0.trimmingCharacters(in: .whitespaces)) }
        let scenarios = IndicatorClipScenarios.all.filter { only.isEmpty || only.contains($0.id) }
        try writeScenarioIndex(to: outputURL)

        NSApplication.shared.setActivationPolicy(.accessory)
        let world = try await CaptureWorld.make()
        defer { world.shutdown() }

        for theme in themes.isEmpty ? IndicatorClipTheme.allCases : themes {
            for scenario in scenarios {
                let frames: [CGImage]
                do {
                    frames = try await film(scenario, theme: theme, world: world, screen: screen)
                } catch let skip as XCTSkip {
                    print("INDICATOR_CLIP_SKIPPED \(scenario.id).\(theme.rawValue): \(skip.message ?? "")")
                    continue
                }
                try writeSheets(frames, scenario: scenario, theme: theme, to: outputURL)
                print("INDICATOR_CLIP \(scenario.id).\(theme.rawValue) frames=\(frames.count) px=\(frames.first?.width ?? 0)x\(frames.first?.height ?? 0)")
            }
        }
    }

    // MARK: - One clip

    private func film(
        _ scenario: IndicatorClipScenario,
        theme: IndicatorClipTheme,
        world: CaptureWorld,
        screen: NSScreen
    ) async throws -> [CGImage] {
        let rig = ClipRig(scenario: scenario, world: world)
        try rig.begin()
        defer { rig.end() }

        let size = scenario.stage
        let origin = CGPoint(x: screen.frame.minX + 40, y: screen.frame.maxY - 60 - size.height)
        let window = NSPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.isOpaque = true
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.appearance = theme.appearance
        window.backgroundColor = theme == .dark ? .black : .white
        let host = NSHostingView(rootView: IndicatorClipStage(theme: theme, scenario: scenario, rig: rig))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        window.setFrame(NSRect(origin: origin, size: size), display: true)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        // Before the first frame: the scene as it starts, given time to settle.
        let clock = ContinuousClock()
        var pending = scenario.steps[...]
        while let step = pending.first, step.at < 0 {
            rig.apply(step.action)
            pending = pending.dropFirst()
        }
        let warmUpEnd = clock.now + .milliseconds(Int(IndicatorClipScenarios.warmUp * 1000))
        while clock.now < warmUpEnd {
            rig.tick(at: 0)
            try await Task.sleep(for: .milliseconds(15))
        }

        let windowID = CGWindowID(window.windowNumber)
        let count = scenario.posterOnly
            ? Int((scenario.poster / IndicatorClipScenarios.frameInterval).rounded()) + 1
            : Int((scenario.duration / IndicatorClipScenarios.frameInterval).rounded())
        var frames: [CGImage] = []
        frames.reserveCapacity(count)
        let start = clock.now
        for index in 0..<count {
            let t = Double(index) * IndicatorClipScenarios.frameInterval
            try await clock.sleep(until: start + .milliseconds(Int(t * 1000)))
            while let step = pending.first, step.at <= t {
                rig.apply(step.action)
                pending = pending.dropFirst()
            }
            rig.tick(at: t)
            // One beat for SwiftUI to commit what this frame changed.
            try await Task.sleep(for: .milliseconds(4))
            guard let image = Self.windowImage?(windowID) else {
                XCTFail("\(scenario.id): could not read the window at frame \(index)")
                return frames
            }
            frames.append(image)
        }
        return frames
    }

    // MARK: - Output

    private func writeScenarioIndex(to directory: URL) throws {
        let clips: [[String: Any]] = IndicatorClipScenarios.all.map { scenario in
            [
                "id": scenario.id,
                "label": scenario.label,
                "caption": scenario.caption,
                "alt": scenario.alt,
                "labs": scenario.labs,
                "posterOnly": scenario.posterOnly,
                "placement": scenario.placement.rawValue,
                "stage": ["width": scenario.stage.width, "height": scenario.stage.height],
                "duration": scenario.duration,
                "poster": scenario.poster,
            ]
        }
        let index: [String: Any] = [
            "frameInterval": IndicatorClipScenarios.frameInterval,
            "clips": clips,
            "uncaptured": IndicatorClipScenarios.uncaptured,
        ]
        let data = try JSONSerialization.data(withJSONObject: index, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: directory.appendingPathComponent("scenarios.json"))
    }

    private func writeSheets(
        _ frames: [CGImage],
        scenario: IndicatorClipScenario,
        theme: IndicatorClipTheme,
        to directory: URL
    ) throws {
        guard let first = frames.first else { return }
        let cellWidth = first.width
        let cellHeight = first.height
        let perSheet = Self.sheetColumns * Self.sheetRows
        let base = "\(scenario.id).\(theme.rawValue)"
        let fileManager = FileManager.default
        for old in (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [] where old.hasPrefix(base + ".sheet-") {
            try? fileManager.removeItem(at: directory.appendingPathComponent(old))
        }
        var sheetCount = 0
        for sheetStart in stride(from: 0, to: frames.count, by: perSheet) {
            let context = try XCTUnwrap(CGContext(
                data: nil,
                width: cellWidth * Self.sheetColumns,
                height: cellHeight * Self.sheetRows,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            for slot in 0..<perSheet where sheetStart + slot < frames.count {
                let column = slot % Self.sheetColumns
                let row = slot / Self.sheetColumns
                // CoreGraphics counts rows from the bottom.
                let rect = CGRect(
                    x: column * cellWidth,
                    y: (Self.sheetRows - 1 - row) * cellHeight,
                    width: cellWidth,
                    height: cellHeight
                )
                context.draw(frames[sheetStart + slot], in: rect)
            }
            let sheet = try XCTUnwrap(context.makeImage())
            let url = directory.appendingPathComponent(String(format: "%@.sheet-%02d.png", base, sheetCount))
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, sheet, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination), url.lastPathComponent)
            sheetCount += 1
        }
        let meta: [String: Any] = [
            "id": scenario.id,
            "theme": theme.rawValue,
            "frames": frames.count,
            "sheets": sheetCount,
            "columns": Self.sheetColumns,
            "rows": Self.sheetRows,
            "cellWidth": cellWidth,
            "cellHeight": cellHeight,
            "stageWidth": scenario.stage.width,
            "stageHeight": scenario.stage.height,
            "frameInterval": IndicatorClipScenarios.frameInterval,
            "posterFrame": min(frames.count - 1, Int((scenario.poster / IndicatorClipScenarios.frameInterval).rounded())),
            "posterOnly": scenario.posterOnly,
        ]
        let data = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: directory.appendingPathComponent("\(base).json"))
    }

    // MARK: - Reading a window

    private typealias WindowListCreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    /// `CGWindowListCreateImage` for one window, at its backing scale. The SDK
    /// marks it unavailable in favour of ScreenCaptureKit, which cannot film
    /// while the screen is asleep or locked; the window server still answers
    /// this, Liquid Glass and all.
    private static let windowImage: ((CGWindowID) -> CGImage?)? = {
        guard let handle = dlopen(nil, RTLD_NOW), let symbol = dlsym(handle, "CGWindowListCreateImage") else { return nil }
        let function = unsafeBitCast(symbol, to: WindowListCreateImage.self)
        let optionIncludingWindow: UInt32 = 1 << 3
        let boundsIgnoreFraming: UInt32 = 1 << 0
        let bestResolution: UInt32 = 1 << 3
        return { windowID in
            function(.null, optionIncludingWindow, windowID, boundsIgnoreFraming | bestResolution)?.takeRetainedValue()
        }
    }()
}

// MARK: - The app the clips run in

/// One `AppState` for every clip: three speech models on this Mac (NVIDIA
/// Parakeet in use), three microphones, and no network.
@MainActor
private final class CaptureWorld {
    let appState: AppState
    let registry: ModelRegistry
    private let root: URL
    private let savedMicOptions: (() -> [MicSwitcherOption])?
    private let savedMicSelect: ((String) -> Bool)?

    static let mics = [
        MicSwitcherOption(id: "built-in", name: "MacBook Pro Microphone", isSelected: false),
        MicSwitcherOption(id: "yeti", name: "Yeti Stereo Microphone", isSelected: true),
        MicSwitcherOption(id: "airpods", name: "AirPods Pro", isSelected: false),
    ]

    private init(appState: AppState, registry: ModelRegistry, root: URL) {
        self.appState = appState
        self.registry = registry
        self.root = root
        let switcher = MicSwitcherPopoverController.shared
        savedMicOptions = switcher.optionsProvider
        savedMicSelect = switcher.onSelect
        switcher.optionsProvider = { CaptureWorld.mics }
        switcher.onSelect = { _ in false }
    }

    static func make() async throws -> CaptureWorld {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IndicatorClips-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let registry = ModelRegistry(
            adapters: [
                CaptureStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3"),
                CaptureStubTranscriber(id: "cohere-transcribe-q8", displayName: "Cohere Transcribe"),
                CaptureStubTranscriber(id: "qwen3-asr-0.6b", displayName: "Qwen3 ASR"),
            ],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        registry.select(id: "parakeet-tdt-0.6b-v3", persistSelection: false)
        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let devices = CaptureWorld.mics.map {
            AudioInputDevice(id: $0.id, name: $0.name, isSystemDefault: $0.id == "built-in", isBuiltIn: $0.id == "built-in")
        }
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { devices }, lidStateProvider: { false }, observeHardware: false
            ),
            modelRegistry: registry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.memoManager.supportRootOverrideForTesting = root
        appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
        try await registry.prepareActive(source: .appLaunch)
        return CaptureWorld(appState: appState, registry: registry, root: root)
    }

    func shutdown() {
        MicSwitcherPopoverController.shared.optionsProvider = savedMicOptions
        MicSwitcherPopoverController.shared.onSelect = savedMicSelect
        appState.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
}

// MARK: - One scene's state

@MainActor
private final class ClipRig {
    let scenario: IndicatorClipScenario
    let world: CaptureWorld
    let coordinator = NotchCoordinator()
    let pill = BottomPillPresentationModel()
    let micro = MicroIndicatorPresentationModel()
    private(set) var glyph: MenuBarMicroGlyphView?
    private var voice: IndicatorClipVoice = .silent
    private var restoreSettings: (() -> Void)?

    init(scenario: IndicatorClipScenario, world: CaptureWorld) {
        self.scenario = scenario
        self.world = world
        coordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
    }

    func begin() throws {
        let settings = world.appState.settingsManager
        switch scenario.surface {
        case .glassPill, .clearGlassPill:
            // Glass, and the surface `capture.sh` asked for (RESONANT_GLASS_CLEAR).
            let saved = (settings.labsAllIndicatorsEnabled, settings.bottomPillLayout)
            let savedLiveWords = settings.liveTranscriptPreviewEnabled
            if settings.bottomPillLayout != .glass { settings.bottomPillLayout = .glass }
            // Filmed with "Show words as you speak" on, its default.
            if !settings.liveTranscriptPreviewEnabled { settings.liveTranscriptPreviewEnabled = true }
            restoreSettings = {
                if settings.bottomPillLayout != saved.1 { settings.bottomPillLayout = saved.1 }
                if settings.liveTranscriptPreviewEnabled != savedLiveWords {
                    settings.liveTranscriptPreviewEnabled = savedLiveWords
                }
            }
            let expectsClear = scenario.surface == .clearGlassPill
            let style = GlassPillFeatureFlag.surfaceStyle(settings: settings)
            if (style == .clear) != expectsClear {
                throw XCTSkip("\(scenario.id) needs RESONANT_GLASS_CLEAR=\(expectsClear ? 1 : 0) (capture.sh sets it)")
            }
        case .classicPill:
            let saved = (settings.labsAllIndicatorsEnabled, settings.bottomPillLayout)
            if !settings.labsAllIndicatorsEnabled { settings.labsAllIndicatorsEnabled = true }
            settings.bottomPillLayout = .classic
            try XCTSkipUnless(settings.bottomPillLayout == .classic, "the Classic layout is not offered")
            restoreSettings = {
                settings.bottomPillLayout = saved.1
                if settings.labsAllIndicatorsEnabled != saved.0 { settings.labsAllIndicatorsEnabled = saved.0 }
                if settings.bottomPillLayout != saved.1 { settings.bottomPillLayout = saved.1 }
            }
        case .micro(let style):
            micro.style = style
        case .menuBarGlyph:
            glyph = MenuBarMicroGlyphView(frame: NSRect(origin: .zero, size: MenuBarMicroGlyphView.viewSize))
        case .notch:
            break
        case .meetingNotch:
            coordinator.isMeetingRecording = true
            coordinator.meetingElapsed = IndicatorClipScenarios.meetingElapsed
            world.appState.meetingRecorderManager?.debugBeginSyntheticRecordingForTesting(
                startedAt: Date().addingTimeInterval(-IndicatorClipScenarios.meetingElapsed - IndicatorClipScenarios.warmUp)
            )
        }
        world.appState.meetingRecorderManager?.debugSetDisplayedElapsedForTesting(IndicatorClipScenarios.meetingElapsed)
        coordinator.liveMeter.recordingElapsed = 4
    }

    func end() {
        glyph?.stop()
        pill.glassHover.close(immediately: true)
        if scenario.surface == .meetingNotch {
            world.appState.meetingRecorderManager?.liveAudioMeter.reset()
        }
        restoreSettings?()
        restoreSettings = nil
    }

    func apply(_ action: IndicatorClipAction) {
        switch action {
        case .present(let shown):
            pill.isPresented = shown
            micro.isPresented = shown
        case .state(let state):
            coordinator.setState(state)
            pill.renderedState = BottomDictationPill.renderedState(for: state)
            micro.renderedState = state
            if let glyph {
                let phase = MenuBarMicroGlyphView.Phase.from(state)
                if phase == .idle {
                    glyph.stop()
                } else {
                    glyph.start(
                        levelProvider: { [coordinator] in coordinator.audioLevel },
                        phase: phase,
                        locked: coordinator.recordingLocked
                    )
                }
            }
        case .locked(let locked):
            coordinator.recordingLocked = locked
            glyph?.update(phase: .from(coordinator.state), locked: locked)
        case .liveText(let text):
            coordinator.recordingLiveText = text
        case .open(let zone):
            pill.glassHover.reduceMotion = false
            pill.glassHover.open(zone)
        case .close:
            pill.glassHover.close()
        case .meeting(let meeting):
            pill.meetingState = meeting
        case .voice(let next):
            voice = next
        }
    }

    func tick(at t: Double) {
        let level = IndicatorClipScenarios.voiceLevel(voice, at: t)
        switch voice {
        case .meeting:
            coordinator.liveMeter.audioLevel = 0
            world.appState.meetingRecorderManager?.liveAudioMeter.update(micLevel: level.mic, systemLevel: level.system)
        case .speaking, .silent:
            coordinator.liveMeter.audioLevel = level.mic
        }
        coordinator.liveMeter.recordingElapsed = 4 + t
    }
}

// MARK: - The stage

/// A flat stage with the real indicator where it sits on a Mac.
private struct IndicatorClipStage: View {
    let theme: IndicatorClipTheme
    let scenario: IndicatorClipScenario
    let rig: ClipRig

    var body: some View {
        let size = scenario.stage
        ZStack(alignment: .topLeading) {
            IndicatorClipWall(theme: theme)
            indicator
                .frame(width: size.width, height: size.height, alignment: alignment)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .environment(\.colorScheme, theme == .dark ? .dark : .light)
    }

    private var alignment: Alignment {
        switch scenario.placement {
        case .center: .center
        case .bottomCenter: .bottom
        case .topCenter: .top
        case .topTrailing: .topTrailing
        case .leading: .leading
        case .bottomLeading: .bottomLeading
        }
    }

    private var ink: Color { theme == .dark ? Color.white.opacity(0.86) : Color.black.opacity(0.82) }

    @ViewBuilder
    private var indicator: some View {
        let appState = rig.world.appState
        switch scenario.surface {
        case .glassPill, .clearGlassPill, .classicPill:
            BottomDictationPillController.pillRootView(
                coordinator: rig.coordinator,
                presentation: rig.pill,
                appState: appState,
                alwaysShow: true
            )
            .frame(width: scenario.stage.width, height: scenario.stage.height)
        case .notch, .meetingNotch:
            NotchContentView(coordinator: rig.coordinator)
                .environment(appState)
                .frame(width: scenario.stage.width, height: scenario.stage.height, alignment: .top)
        case .micro(.caretDot):
            // Beside the text cursor, where the words will go.
            HStack(spacing: 1) {
                Text("Next: ship the level meter, then")
                    .font(.system(size: 13))
                    .foregroundStyle(ink)
                    .fixedSize()
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(width: 1.5, height: 16)
                microView(.caretDot)
            }
            .offset(x: 8)
        case .micro(.windowCornerPip):
            // On the corner of the window you write in.
            IndicatorClipWindow(theme: theme)
                .overlay(alignment: .topTrailing) {
                    microView(.windowCornerPip).offset(x: 10, y: -10)
                }
                .padding(EdgeInsets(top: 26, leading: 34, bottom: 0, trailing: 34))
        case .micro(let style):
            microView(style)
        case .menuBarGlyph:
            IndicatorClipMenuBar(theme: theme) {
                if let glyph = rig.glyph {
                    IndicatorClipNSView(view: glyph)
                        .frame(width: MenuBarMicroGlyphView.viewSize.width, height: MenuBarMicroGlyphView.viewSize.height)
                }
            }
        }
    }

    private func microView(_ style: DictationIndicatorStyle) -> some View {
        let size = MicroDictationIndicatorController.panelSize(for: style, glassOrbSize: rig.world.appState.settingsManager.glassOrbSize)
        return MicroDictationIndicatorRootView(coordinator: rig.coordinator, presentation: rig.micro, onSliverAction: {})
            .environment(rig.world.appState)
            .frame(width: size.width, height: size.height)
    }
}

/// A window to write in, for the window corner pip.
private struct IndicatorClipWindow: View {
    let theme: IndicatorClipTheme

    var body: some View {
        let dark = theme == .dark
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Circle().fill(Color(red: 1, green: 0.37, blue: 0.34)).frame(width: 9, height: 9)
                Circle().fill(Color(red: 1, green: 0.74, blue: 0.18)).frame(width: 9, height: 9)
                Circle().fill(Color(red: 0.16, green: 0.79, blue: 0.25)).frame(width: 9, height: 9)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(dark ? Color(white: 0.17) : Color(white: 0.965))
            Rectangle().fill(dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)).frame(height: 0.5)
            Spacer(minLength: 0)
        }
        .background(dark ? Color(white: 0.14) : Color.white)
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 10, topTrailingRadius: 10, style: .continuous))
        .overlay {
            UnevenRoundedRectangle(topLeadingRadius: 10, topTrailingRadius: 10, style: .continuous)
                .strokeBorder(dark ? Color.white.opacity(0.1) : Color.black.opacity(0.1), lineWidth: 0.5)
        }
    }
}

/// The stage: one flat neutral per theme, the same as `--mu-stage` in
/// `indicator-museum.css`, so a clip sits seamlessly in its frame. Flat on
/// purpose: a gradient dithers into noise that a GIF cannot compress.
private struct IndicatorClipWall: View {
    let theme: IndicatorClipTheme

    var body: some View {
        theme == .dark ? IndicatorClipWall.dark : IndicatorClipWall.light
    }

    static let dark = Color(red: 0x2c / 255, green: 0x30 / 255, blue: 0x38 / 255)
    static let light = Color(red: 0xec / 255, green: 0xee / 255, blue: 0xf2 / 255)
}

/// A menu bar for the menu bar glyph to live in, next to the clock.
private struct IndicatorClipMenuBar<Glyph: View>: View {
    static var height: CGFloat { 24 }
    let theme: IndicatorClipTheme
    @ViewBuilder var glyph: Glyph

    var body: some View {
        HStack(spacing: 12) {
            Spacer(minLength: 0)
            glyph
            Text("Tue 9:41")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(theme == .dark ? Color.white.opacity(0.88) : Color.black.opacity(0.82))
        }
        .padding(.horizontal, 12)
        .frame(height: Self.height)
        .frame(maxWidth: .infinity)
        .background(theme == .dark ? Color(white: 0.12, opacity: 0.55) : Color.white.opacity(0.62))
    }
}

private struct IndicatorClipNSView: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class CaptureStubTranscriber: Transcriber, @unchecked Sendable {
    let id: String
    let displayName: String
    let description = "Indicator clip transcriber"
    let requiresDownload = true
    let downloadSizeBytes: Int64 = 1
    let modelURL: URL? = nil
    let supportedLanguageCodes: Set<String> = []
    let supportsAutoLanguageDetection = true
    var isDownloaded: Bool { true }
    var isLoaded: Bool { true }

    init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {}
    func load() async throws {}
    func transcribe(audioURL: URL, language: String?) async throws -> String { "" }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String { "" }
    func unload() {}
    func purgeDownloadedModel() {}
}
