import Defaults
import XCTest
@testable import Resonant

/// Glass Orb voice response and hold ring, the indicator mic card, and the
/// callout that brings live words and errors out of the chosen indicator.
@MainActor
final class IndicatorPolishTests: XCTestCase {

    // MARK: Orb follows the voice

    func testOrbIsStillInSilenceAndScalesWithLoudness() {
        typealias Envelope = GlassOrbVoiceEnvelope
        XCTAssertEqual(Envelope.target(forLevel: 0), 0)
        XCTAssertEqual(Envelope.target(forLevel: Double(RecordingSilenceTracker.silenceThreshold) / 2), 0)
        XCTAssertEqual(Envelope.target(forLevel: 0.25), 0, "room noise (about -45 dBFS) keeps the orb still")
        XCTAssertEqual(Envelope.target(forLevel: .nan), 0)

        let soft = Envelope.target(forLevel: 0.5)    // about -30 dBFS
        let normal = Envelope.target(forLevel: 0.65)
        let loud = Envelope.target(forLevel: 0.82)   // about -11 dBFS
        XCTAssertGreaterThan(soft, 0)
        XCTAssertLessThan(soft, 0.5, "soft speech is a small motion")
        XCTAssertLessThan(soft, normal)
        XCTAssertLessThan(normal, loud)
        XCTAssertEqual(loud, 1, accuracy: 0.0001)
    }

    func testOrbEnvelopeAttacksFastAndReleasesSlowly() {
        var envelope = GlassOrbVoiceEnvelope()
        // One attack time constant gets about 63% of the way up.
        let up = envelope.step(toward: 1, dt: GlassOrbVoiceEnvelope.attack)
        XCTAssertEqual(up, 1 - exp(-1), accuracy: 0.001)

        var falling = GlassOrbVoiceEnvelope()
        for _ in 0..<60 { _ = falling.step(toward: 1, dt: 1.0 / 60.0) }
        XCTAssertGreaterThan(falling.value, 0.99)
        // The same 60 ms down only loses about a fifth: release is slower.
        let down = falling.step(toward: 0, dt: GlassOrbVoiceEnvelope.attack)
        XCTAssertGreaterThan(down, 0.75)

        for _ in 0..<240 { _ = falling.step(toward: 0, dt: 1.0 / 60.0) }
        XCTAssertEqual(falling.value, 0, "silence settles to exactly still")

        // A bad frame time changes nothing.
        let before = falling.value
        XCTAssertEqual(falling.step(toward: 1, dt: 0), before)
        XCTAssertEqual(falling.step(toward: 1, dt: .infinity), before)
    }

    func testOrbIdleMotionIsSlowerThanSpeech() {
        let silent = GlassOrbVoiceEnvelope.motionRate(for: .listening(mode: .dictation), energy: 0)
        let loud = GlassOrbVoiceEnvelope.motionRate(for: .listening(mode: .dictation), energy: 1)
        XCTAssertLessThan(silent, 0.5)
        XCTAssertGreaterThan(loud, silent * 3)
        XCTAssertLessThan(GlassOrbVoiceEnvelope.motionRate(for: .idle, energy: 1), silent + 0.001)
    }

    // MARK: Hold ring

    func testOrbRingSaysHoldVersusHandsFree() {
        let listening = MicroIndicatorPhase.listening(mode: .dictation)
        XCTAssertEqual(GlassOrbRing.resolve(phase: listening, isLocked: false, hotkeyMode: .hold), .hold)
        XCTAssertEqual(GlassOrbRing.resolve(phase: listening, isLocked: true, hotkeyMode: .hold), .handsFree)
        XCTAssertEqual(GlassOrbRing.resolve(phase: listening, isLocked: false, hotkeyMode: .toggle), .handsFree)
        XCTAssertEqual(GlassOrbRing.resolve(phase: .command, isLocked: false, hotkeyMode: .hold), .hold)
        XCTAssertEqual(GlassOrbRing.resolve(phase: .processing, isLocked: true, hotkeyMode: .hold), .none)
        XCTAssertEqual(GlassOrbRing.resolve(phase: .error, isLocked: false, hotkeyMode: .hold), .none)
        XCTAssertNotEqual(GlassOrbRing.hold.shaderValue, GlassOrbRing.handsFree.shaderValue)
        XCTAssertEqual(GlassOrbRing.none.shaderValue, 0)
    }

    // MARK: Mic card

    func testMicCardShowsOnlyTheNameUnlessItIsAFallback() {
        let selected = RecordingMicrophoneInfo(name: "Yeti Stereo Microphone", reason: "Selected in Settings", isFallback: false)
        XCTAssertEqual(MicSwitcherPolicy.displayName(for: selected), "Yeti Stereo")
        XCTAssertNil(MicSwitcherPolicy.fallbackTooltip(for: selected), "no 'Selected in Settings' on hover")
        XCTAssertFalse(MicSwitcherPolicy.glyphIsWarning(selected))
        XCTAssertEqual(MicSwitcherPolicy.accessibilityLabel(for: selected), "Microphone: Yeti Stereo Microphone")

        let automatic = RecordingMicrophoneInfo(name: "MacBook Pro Microphone", reason: "Automatic priority", isFallback: false)
        XCTAssertNil(MicSwitcherPolicy.fallbackTooltip(for: automatic))

        let fallback = RecordingMicrophoneInfo.make(
            name: "MacBook Pro Microphone",
            selection: .device("yeti"),
            usesFallback: true,
            unavailableDeviceName: "Yeti Stereo Microphone",
            isSystemDefault: true
        )
        XCTAssertEqual(fallback?.unavailableName, "Yeti Stereo Microphone")
        XCTAssertEqual(fallback.flatMap(MicSwitcherPolicy.fallbackTooltip(for:)), "Yeti Stereo unavailable")
        // The warning moved into a tooltip; VoiceOver still hears it with the name.
        XCTAssertEqual(
            fallback.map(MicSwitcherPolicy.accessibilityLabel(for:)),
            "Microphone: MacBook Pro Microphone. Yeti Stereo unavailable"
        )
        XCTAssertEqual(fallback.map(MicSwitcherPolicy.glyphIsWarning), true, "the orange glyph is the one fallback cue")
        let bareFallback = RecordingMicrophoneInfo(name: "MacBook Pro Microphone", reason: nil, isFallback: true)
        XCTAssertEqual(MicSwitcherPolicy.fallbackTooltip(for: bareFallback), "Fallback")

        let long = RecordingMicrophoneInfo(name: "Elgato Wave:3 Studio Condenser Broadcast Microphone", reason: nil, isFallback: false)
        XCTAssertLessThanOrEqual(MicSwitcherPolicy.displayName(for: long).count, 40)
    }

    func testMicPickerPendingNameComparesTheCheckedRowWhenNamesCollide() {
        let options = [
            MicSwitcherOption(id: "usb-a", name: "USB Microphone", isSelected: true),
            MicSwitcherOption(id: "usb-b", name: "USB Microphone", isSelected: false),
            MicSwitcherOption(id: "built-in", name: "MacBook Pro Microphone", isSelected: false),
        ]
        // Same name, same row: already recording, no "next recording" note.
        XCTAssertNil(MicSwitcherPolicy.pendingName(picking: options[0], options: options, recordingName: "USB Microphone"))
        // Same name, other device: it takes over next recording.
        XCTAssertEqual(
            MicSwitcherPolicy.pendingName(picking: options[1], options: options, recordingName: "USB Microphone"),
            "USB Microphone"
        )
        // Unique names compare by name.
        XCTAssertEqual(
            MicSwitcherPolicy.pendingName(picking: options[2], options: options, recordingName: "USB Microphone"),
            "MacBook Pro Microphone"
        )
        XCTAssertNil(MicSwitcherPolicy.pendingName(picking: options[2], options: options, recordingName: "MacBook Pro Microphone"))
        XCTAssertEqual(MicSwitcherPolicy.pendingName(picking: options[2], options: options, recordingName: nil), "MacBook Pro Microphone")
    }

    func testMicPickerChecksTheChosenMicAndKeepsItListed() {
        let devices = (0..<9).map { index in
            AudioInputDevice(id: "mic-\(index)", name: "Mic \(index)", isSystemDefault: index == 0, isBuiltIn: index == 0)
        } + [
            AudioInputDevice(id: "gone", name: "Unplugged", isSystemDefault: false, isBuiltIn: false, isAvailable: false),
            AudioInputDevice(id: "mic-1", name: "Mic 1 duplicate", isSystemDefault: false, isBuiltIn: false),
        ]

        let explicit = MicSwitcherPolicy.options(devices: devices, selection: .device("mic-2"), capturingUID: "mic-0", lidClosed: false)
        XCTAssertEqual(explicit.count, MicSwitcherPolicy.maxListedDevices)
        XCTAssertEqual(explicit.filter(\.isSelected).map(\.id), ["mic-2"])
        XCTAssertFalse(explicit.contains { $0.id == "gone" }, "unavailable mics are not offered")
        XCTAssertEqual(Set(explicit.map(\.id)).count, explicit.count, "no duplicates")

        // An explicit choice past the short list is still shown, checked.
        let farSelection = MicSwitcherPolicy.options(devices: devices, selection: .device("mic-8"), capturingUID: nil, lidClosed: false)
        XCTAssertEqual(farSelection.count, MicSwitcherPolicy.maxListedDevices)
        XCTAssertEqual(farSelection.last?.id, "mic-8")
        XCTAssertTrue(farSelection.last?.isSelected == true)

        // Automatic: the mic now recording is the checked one.
        let automatic = MicSwitcherPolicy.options(devices: devices, selection: .automatic, capturingUID: "mic-3", lidClosed: false)
        XCTAssertEqual(automatic.filter(\.isSelected).map(\.id), ["mic-3"])

        XCTAssertTrue(MicSwitcherPolicy.options(devices: [], selection: .automatic, capturingUID: nil, lidClosed: false).isEmpty)
    }

    func testMicPickerOffersExactlyWhatTheRouterCanUse() {
        let devices = [
            AudioInputDevice(id: "builtin", name: "MacBook Pro Microphone", isSystemDefault: true, isBuiltIn: true),
            AudioInputDevice(id: "usb", name: "USB Mic", isSystemDefault: false, isBuiltIn: false),
            AudioInputDevice(id: "gone", name: "Unplugged", isSystemDefault: false, isBuiltIn: false, isAvailable: false),
        ]
        for lidClosed in [false, true] {
            let picker = MicSwitcherPolicy.options(
                devices: devices, selection: .automatic, capturingUID: nil, lidClosed: lidClosed
            ).map(\.id)
            let routable = devices.filter { MicrophoneRoutingPolicy.isSelectable($0, lidClosed: lidClosed) }.map(\.id)
            XCTAssertEqual(picker, routable, "lidClosed=\(lidClosed)")
            for id in picker {
                let routed = MicrophoneRoutingPolicy.candidates(
                    devices: devices, selection: .device(id), priorityUIDs: [], lidClosed: lidClosed
                )
                XCTAssertEqual(routed.first?.id, id, "a picked mic is the one the router uses")
            }
        }
        let lidClosed = MicSwitcherPolicy.options(devices: devices, selection: .device("builtin"), capturingUID: nil, lidClosed: true)
        XCTAssertFalse(lidClosed.contains { $0.id == "builtin" }, "built-in mic behind a closed lid is not offered")
    }

    // MARK: Picker dismissal

    func testEscapeOnlyClosesAnOpenPicker() {
        let switcher = MicSwitcherPopoverController.shared
        switcher.dismiss()
        XCTAssertFalse(switcher.isExpanded)
        XCTAssertFalse(switcher.consumeEscape(), "with no picker open, Escape keeps its meaning")
    }

    func testLocalClicksOutsideThePickerPanelCloseIt() {
        let picker = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        let other = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        XCTAssertFalse(MicSwitcherPopoverController.isOutsidePicker(eventWindow: picker, picker: picker))
        XCTAssertTrue(MicSwitcherPopoverController.isOutsidePicker(eventWindow: other, picker: picker))
        XCTAssertTrue(MicSwitcherPopoverController.isOutsidePicker(eventWindow: nil, picker: picker))
    }

    // MARK: Passive mic warning vs. live words

    func testLiveWordsStackBeyondThePassiveMicWarning() {
        let orb = CGRect(x: 500, y: 100, width: 40, height: 40)
        let warning = CGRect(x: 470, y: 148, width: 100, height: 34)    // above the orb
        let anchor = MicroIndicatorCalloutPlacement.anchor(indicator: orb, passiveMicCard: warning)
        XCTAssertEqual(anchor, orb.union(warning))

        let card = CGSize(width: 220, height: 40)
        let clamp = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = FloatingTooltipPlacement.cardOrigin(cardSize: card, anchor: anchor, edge: .above, clampRect: clamp)
        let liveFrame = CGRect(origin: origin, size: card)
        XCTAssertFalse(liveFrame.intersects(warning), "the live words don't cover the mic warning")
        XCTAssertGreaterThanOrEqual(liveFrame.minY, warning.maxY)

        XCTAssertEqual(MicroIndicatorCalloutPlacement.anchor(indicator: orb, passiveMicCard: nil), orb)
        XCTAssertEqual(MicroIndicatorCalloutPlacement.anchor(indicator: orb, passiveMicCard: .zero), orb)
    }

    // MARK: Live words and errors come out of the indicator

    func testCalloutCarriesLiveWordsOnTheOrbAndErrorsOnEveryFloatingStyle() {
        let recording = NotchOverlayState.recording(mode: .dictation, level: 0.4, elapsed: 2)
        XCTAssertEqual(
            MicroIndicatorCalloutContent.resolve(state: recording, style: .glassOrb, liveText: "  hello there "),
            .live("hello there")
        )
        XCTAssertNil(MicroIndicatorCalloutContent.resolve(state: recording, style: .glassOrb, liveText: "  "))
        XCTAssertNil(MicroIndicatorCalloutContent.resolve(state: recording, style: .caretDot, liveText: "hello"),
                     "the tiny styles carry no words")
        XCTAssertNil(MicroIndicatorCalloutContent.resolve(state: recording, style: .bottomPill, liveText: "hello"),
                     "the pill draws its own words")

        let error = NotchOverlayState.error(message: "Couldn't paste", subtype: .paste)
        for style in DictationIndicatorStyle.allCases where style.usesFloatingMicroPanel {
            XCTAssertEqual(
                MicroIndicatorCalloutContent.resolve(state: error, style: style, liveText: nil),
                .issue(message: "Couldn't paste", subtype: .paste),
                "\(style) brings the error out of itself"
            )
        }
        XCTAssertNil(MicroIndicatorCalloutContent.resolve(state: error, style: .notch, liveText: nil))
        XCTAssertNil(MicroIndicatorCalloutContent.resolve(state: .processing(progress: 0.5, stage: "Transcribing"), style: .glassOrb, liveText: "x"))
        XCTAssertTrue(MicroIndicatorCalloutContent.issue(message: "x", subtype: .generic).isInteractive)
        XCTAssertFalse(MicroIndicatorCalloutContent.live("x").isInteractive)
    }

    func testFloatingMicroIndicatorsKeepErrorsOffTheNotch() {
        let coordinator = NotchCoordinator()
        coordinator.dictationAtBottom = true
        coordinator.dictationUsesMicroIndicator = true
        coordinator.dictationMicroIndicatorShowsIssues = true

        coordinator.setState(.error(message: "Microphone permission required", subtype: .microphone))
        XCTAssertEqual(coordinator.presentationStyle(for: .panel), .compact, "the orb's callout shows it")

        // The menu bar glyph has no room for a card: the notch still takes it.
        coordinator.dictationMicroIndicatorShowsIssues = false
        XCTAssertNotEqual(coordinator.presentationStyle(for: .panel), .compact)
    }

    // MARK: Live preview default

    func testFieldStreamingIsOffByDefault() {
        // No launch migration touches it: an opt-in stays on.
        XCTAssertFalse(Defaults.Keys.liveFieldStreamingEnabled.defaultValue, "off by default")
    }
}
