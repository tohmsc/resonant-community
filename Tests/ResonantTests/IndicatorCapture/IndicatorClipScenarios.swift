import AppKit
import Foundation
@testable import Resonant

// The scripts behind the indicator clips in Settings › Indicators. Each clip is
// the shipping indicator view, driven through one short scene in real time and
// filmed by `IndicatorClipCaptureTests`. `scripts/indicator_clips/capture.sh`
// runs the capture and `encode.py` turns it into the GIFs and posters in
// `Sources/Resonant/WebUIBundle/indicators/`. This file is part of the clips'
// `sourceHash`: change a scene here and the manifest asks for a new capture.

/// The appearance a clip is filmed in. The stage behind the indicator is the
/// museum's stage colour in that theme (`--mu-stage`), baked in so glass
/// edges never meet GIF's one-bit transparency.
enum IndicatorClipTheme: String, CaseIterable, Sendable {
    case dark
    case light

    var appearance: NSAppearance? {
        NSAppearance(named: self == .dark ? .darkAqua : .aqua)
    }
}

/// Which real view a clip films.
enum IndicatorClipSurface: Equatable, Sendable {
    /// `BottomDictationPill`, Glass layout (the default indicator).
    case glassPill
    /// The same pill on clear glass (Labs).
    case clearGlassPill
    /// `BottomDictationPill`, Classic layout (Labs).
    case classicPill
    /// `NotchContentView` during a dictation.
    case notch
    /// `NotchContentView` carrying a meeting (the meeting ears).
    case meetingNotch
    /// `MicroDictationIndicatorRootView` in one of its floating styles.
    case micro(DictationIndicatorStyle)
    /// `MenuBarMicroGlyphView` in a menu bar strip.
    case menuBarGlyph
}

/// What the microphone hears while a clip runs.
enum IndicatorClipVoice: Sendable {
    case silent
    /// A dictation: phrases with pauses between them.
    case speaking
    /// A call: you, then the other side.
    case meeting
}

enum IndicatorClipAction {
    /// The pill (or indicator) comes in or goes.
    case present(Bool)
    case state(NotchOverlayState)
    case locked(Bool)
    case liveText(String?)
    /// A part of the Glass pill is hovered: its menu drops out.
    case open(GlassPillZone)
    case close
    case meeting(GlassPillMeetingState?)
    case voice(IndicatorClipVoice)
}

struct IndicatorClipStep {
    /// Seconds from the first filmed frame. Negative steps run before filming.
    let at: Double
    let action: IndicatorClipAction

    init(_ at: Double, _ action: IndicatorClipAction) {
        self.at = at
        self.action = action
    }
}

struct IndicatorClipScenario {
    let id: String
    let label: String
    let caption: String
    let alt: String
    let labs: Bool
    let surface: IndicatorClipSurface
    /// The stage in points. Filmed at the display's scale (2x).
    let stage: CGSize
    /// Where the indicator sits on the stage.
    let placement: IndicatorClipPlacement
    /// Seconds filmed. The GIF loops over exactly this.
    let duration: Double
    /// The still for Reduce Motion, in seconds from the first frame.
    let poster: Double
    /// Only a poster: nothing in this scene moves.
    let posterOnly: Bool
    let steps: [IndicatorClipStep]

    init(
        id: String,
        label: String,
        caption: String,
        alt: String,
        labs: Bool = false,
        surface: IndicatorClipSurface,
        stage: CGSize = IndicatorClipScenarios.pillStage,
        placement: IndicatorClipPlacement = .bottomCenter,
        duration: Double,
        poster: Double,
        posterOnly: Bool = false,
        steps: [IndicatorClipStep]
    ) {
        self.id = id
        self.label = label
        self.caption = caption
        self.alt = alt
        self.labs = labs
        self.surface = surface
        self.stage = stage
        self.placement = placement
        self.duration = duration
        self.poster = poster
        self.posterOnly = posterOnly
        self.steps = steps
    }
}

/// Where the indicator sits on its stage, and so where Settings anchors the
/// clip on its own stage (an edge indicator stays on the edge).
enum IndicatorClipPlacement: String, Equatable, Sendable {
    case center
    case bottomCenter
    case topCenter
    case topTrailing
    case leading
    case bottomLeading
}

enum IndicatorClipScenarios {
    /// One frame every 30 ms: GIF's 3 cs delay, about 33 fps.
    static let frameInterval: Double = 0.03
    /// Time the scene gets on screen before the first frame.
    static let warmUp: Double = 0.9

    /// The Glass pill's stage: room above the pill for its tallest menu.
    static let pillStage = CGSize(width: 360, height: 200)
    static let classicStage = CGSize(width: 440, height: 120)
    static let microStage = CGSize(width: 240, height: 120)
    static let notchStage = CGSize(width: 600, height: 120)

    static let phrase = "Let’s move the launch review to Thursday and send Sara the notes"
    static let meetingTitle = "Weekly sync"
    static let meetingElapsed: TimeInterval = 12 * 60 + 4

    static let listening = NotchOverlayState.recording(mode: .dictation, level: 0, elapsed: 0)

    /// A deterministic voice: syllables in phrases, a breath between them.
    static func voiceLevel(_ voice: IndicatorClipVoice, at t: Double) -> (mic: Float, system: Float) {
        switch voice {
        case .silent:
            return (0, 0)
        case .speaking:
            return (speech(t, period: 2.6, speaking: 2.1), 0)
        case .meeting:
            let you = speech(t, period: 3.0, speaking: 1.3)
            let them = speech(max(0, t - 1.45), period: 3.0, speaking: 1.3)
            return (you, them * 0.92)
        }
    }

    private static func speech(_ t: Double, period: Double, speaking: Double) -> Float {
        let phrase = t.truncatingRemainder(dividingBy: period)
        let on = phrase < speaking ? min(1, phrase * 5, (speaking - phrase) * 5) : 0
        let syllables = 0.55 + 0.45 * sin(t * 9.1) * sin(t * 3.7 + 1.3)
        return Float(max(0.03, on * (0.32 + 0.6 * abs(syllables))))
    }

    /// Words of `phrase` arriving as if spoken, from `start`, one every `every` seconds.
    static func spokenWords(from start: Double, every: Double) -> [IndicatorClipStep] {
        let words = phrase.split(separator: " ")
        return words.indices.map { i in
            IndicatorClipStep(start + Double(i) * every, .liveText(words[...i].joined(separator: " ")))
        }
    }

    // MARK: - The Glass pill (default indicator)

    static let glassPill: [IndicatorClipScenario] = [
        IndicatorClipScenario(
            id: "idle",
            label: "At rest",
            caption: "The model’s maker, a quiet waveform, and the mic. Nothing else.",
            alt: "The Glass pill at rest: the NVIDIA logo, flat bars and a microphone.",
            surface: .glassPill,
            duration: 0.3,
            poster: 0.15,
            posterOnly: true,
            steps: [
                IndicatorClipStep(-1, .state(listening)),
                IndicatorClipStep(-1, .present(true)),
            ]
        ),
        IndicatorClipScenario(
            id: "listening",
            label: "Listening",
            caption: "Hold the key and talk. The bars follow your voice.",
            alt: "The Glass pill rises from the bottom of the screen and its bars move with a voice.",
            surface: .glassPill,
            duration: 3.6,
            poster: 1.4,
            steps: [
                IndicatorClipStep(-1, .state(listening)),
                IndicatorClipStep(-1, .present(false)),
                IndicatorClipStep(0.12, .present(true)),
                IndicatorClipStep(0.3, .voice(.speaking)),
                IndicatorClipStep(2.9, .voice(.silent)),
                IndicatorClipStep(3.0, .present(false)),
            ]
        ),
        IndicatorClipScenario(
            id: "hands-free",
            label: "Hands-free",
            caption: "Tap the key twice and let go. The lock shows it keeps listening.",
            alt: "While listening, the microphone in the Glass pill turns into a lock.",
            surface: .glassPill,
            duration: 3.3,
            poster: 1.6,
            steps: [
                IndicatorClipStep(-1, .state(listening)),
                IndicatorClipStep(-1, .present(true)),
                IndicatorClipStep(-1, .voice(.speaking)),
                IndicatorClipStep(0.6, .locked(true)),
                IndicatorClipStep(2.9, .locked(false)),
            ]
        ),
        IndicatorClipScenario(
            id: "live-words",
            label: "Words",
            caption: "Your words stream above the pill as you speak, one row, newest on the right.",
            alt: "As you speak, your words stream in one row above the Glass pill, wider than the pill, with older words dissolving off the left edge.",
            surface: .glassPill,
            duration: 3.7,
            poster: 2.95,
            steps: [
                IndicatorClipStep(-1, .state(listening)),
                IndicatorClipStep(-1, .present(true)),
                IndicatorClipStep(-1, .voice(.speaking)),
                // No hover: with "Show words as you speak" on, the first word
                // brings the bubble out by itself.
            ] + spokenWords(from: 0.25, every: 0.2) + [
                // You stop talking: the words go back into the pill.
                IndicatorClipStep(3.2, .liveText(nil)),
            ]
        ),
        IndicatorClipScenario(
            id: "hover-models",
            label: "Models",
            caption: "Hover the logo to switch speech models.",
            alt: "Hovering the NVIDIA logo drops a list of speech models out of the Glass pill.",
            surface: .glassPill,
            duration: 3.0,
            poster: 1.4,
            steps: [
                IndicatorClipStep(-1, .state(listening)),
                IndicatorClipStep(-1, .present(true)),
                IndicatorClipStep(-1, .voice(.speaking)),
                IndicatorClipStep(0.25, .open(.model)),
                IndicatorClipStep(2.3, .close),
            ]
        ),
        IndicatorClipScenario(
            id: "hover-mode",
            label: "Microphone",
            caption: "Hover the mic to pick another one, mid-sentence.",
            alt: "Hovering the microphone drops a list of microphones out of the right side of the Glass pill.",
            surface: .glassPill,
            duration: 3.0,
            poster: 1.4,
            steps: [
                IndicatorClipStep(-1, .state(listening)),
                IndicatorClipStep(-1, .present(true)),
                IndicatorClipStep(-1, .voice(.speaking)),
                IndicatorClipStep(0.25, .open(.mic)),
                IndicatorClipStep(2.3, .close),
            ]
        ),
        IndicatorClipScenario(
            id: "working",
            label: "Working",
            caption: "Let go: the logo turns into the Resonant mark while the words are written.",
            alt: "After listening, the Glass pill’s logo turns while it transcribes, then the pill goes.",
            surface: .glassPill,
            duration: 3.6,
            poster: 1.5,
            steps: [
                IndicatorClipStep(-1, .state(listening)),
                IndicatorClipStep(-1, .present(false)),
                IndicatorClipStep(0.05, .present(true)),
                IndicatorClipStep(0.1, .voice(.speaking)),
                IndicatorClipStep(0.75, .voice(.silent)),
                IndicatorClipStep(0.8, .state(.processing(progress: 0, stage: "Transcribing"))),
                IndicatorClipStep(2.9, .present(false)),
            ]
        ),
        IndicatorClipScenario(
            id: "error-fix",
            label: "Error",
            caption: "When something’s wrong, the fix comes out with it.",
            alt: "A hazard replaces the microphone and a card with the problem and a one-click fix drops out of the Glass pill.",
            surface: .glassPill,
            duration: 3.6,
            poster: 1.9,
            steps: [
                IndicatorClipStep(-1, .state(listening)),
                IndicatorClipStep(-1, .present(true)),
                IndicatorClipStep(0.4, .state(.error(message: "No sound from Yeti Stereo Microphone", subtype: .microphone))),
                IndicatorClipStep(3.1, .close),
                IndicatorClipStep(3.3, .state(listening)),
            ]
        ),
        IndicatorClipScenario(
            id: "meeting",
            label: "Meeting",
            caption: "In a call, the same pill records both sides: orange is you, lilac is them.",
            alt: "The Glass pill during a meeting: a red record dot, bars for both voices, the time and the microphone.",
            surface: .glassPill,
            duration: 3.0,
            poster: 0.9,
            steps: [
                IndicatorClipStep(-1, .state(.idle)),
                IndicatorClipStep(-1, .meeting(.recording(title: meetingTitle, isPaused: false, healthWarning: nil, healthSubtype: nil))),
                IndicatorClipStep(-1, .present(true)),
                IndicatorClipStep(-1, .voice(.meeting)),
            ]
        ),
        IndicatorClipScenario(
            id: "meeting-hover",
            label: "Meeting controls",
            caption: "Hover the record dot to pause or open your notes.",
            alt: "Hovering the record dot drops pause and notes controls out of the meeting pill.",
            surface: .glassPill,
            duration: 3.0,
            poster: 1.4,
            steps: [
                IndicatorClipStep(-1, .state(.idle)),
                IndicatorClipStep(-1, .meeting(.recording(title: meetingTitle, isPaused: false, healthWarning: nil, healthSubtype: nil))),
                IndicatorClipStep(-1, .present(true)),
                IndicatorClipStep(-1, .voice(.meeting)),
                IndicatorClipStep(0.25, .open(.model)),
                IndicatorClipStep(2.3, .close),
            ]
        ),
    ]

    // MARK: - Labs indicators (a listening loop each)

    private static func labsLoop(
        id: String,
        label: String,
        caption: String,
        alt: String,
        surface: IndicatorClipSurface,
        stage: CGSize = microStage,
        placement: IndicatorClipPlacement,
        state: NotchOverlayState = listening,
        voice: IndicatorClipVoice = .speaking,
        extra: [IndicatorClipStep] = []
    ) -> IndicatorClipScenario {
        IndicatorClipScenario(
            id: id,
            label: label,
            caption: caption,
            alt: alt,
            labs: true,
            surface: surface,
            stage: stage,
            placement: placement,
            duration: 2.6,
            poster: 0.9,
            steps: [
                IndicatorClipStep(-1, .state(state)),
                IndicatorClipStep(-1, .present(true)),
                IndicatorClipStep(-1, .voice(voice)),
            ] + extra
        )
    }

    static let labs: [IndicatorClipScenario] = [
        labsLoop(
            id: "clear-glass",
            label: "Clear glass",
            caption: "The Glass pill on clear glass: its ink follows light and dark.",
            alt: "A clear Glass pill listening, its bars moving with a voice.",
            surface: .clearGlassPill,
            stage: CGSize(width: 360, height: 96),
            placement: .bottomCenter
        ),
        labsLoop(
            id: "notch",
            label: "Top Notch",
            caption: "Grows out of the notch at the top of the screen.",
            alt: "The notch at the top of the screen widens to show a listening orb and bars.",
            surface: .notch,
            stage: notchStage,
            placement: .topCenter
        ),
        labsLoop(
            id: "glassOrb",
            label: "Glass Orb",
            caption: "A drop of glass you can put anywhere. It swells with your voice.",
            alt: "A small glass orb that swells and ripples with a voice.",
            surface: .micro(.glassOrb),
            placement: .center
        ),
        labsLoop(
            id: "caretDot",
            label: "Caret Dot",
            caption: "A dot beside the text cursor, where the words will go.",
            alt: "A small dot that pulses with a voice.",
            surface: .micro(.caretDot),
            placement: .center
        ),
        labsLoop(
            id: "bezelSlit",
            label: "Bezel Slit",
            caption: "A sliver of light on the bottom edge of the screen.",
            alt: "A thin bar of light on the bottom edge that brightens with a voice.",
            surface: .micro(.bezelSlit),
            placement: .bottomCenter
        ),
        labsLoop(
            id: "menuBarGlyph",
            label: "Menu Bar Glyph",
            caption: "Lives in the menu bar, next to the clock.",
            alt: "A small glyph in the menu bar whose ticks move with a voice.",
            surface: .menuBarGlyph,
            placement: .topTrailing
        ),
        labsLoop(
            id: "leftMarginSliver",
            label: "Left Margin Sliver",
            caption: "A tab on the left edge of the screen.",
            alt: "A narrow tab on the left edge of the screen that moves with a voice.",
            surface: .micro(.leftMarginSliver),
            placement: .leading
        ),
        labsLoop(
            id: "cornerChamfer",
            label: "Corner Chamfer",
            caption: "A quarter circle in the bottom-left corner.",
            alt: "A quarter circle in the bottom-left corner that glows with a voice.",
            surface: .micro(.cornerChamfer),
            placement: .bottomLeading
        ),
        labsLoop(
            id: "windowCornerPip",
            label: "Window Corner Pip",
            caption: "A pip on the corner of the window you’re writing in.",
            alt: "A small pip near the corner of a window that pulses with a voice.",
            surface: .micro(.windowCornerPip),
            placement: .topTrailing
        ),
        labsLoop(
            id: "bottomPill-classic",
            label: "Classic pill",
            caption: "The Bottom Pill’s classic layout: the words and the key you’re holding.",
            alt: "A dark pill at the bottom of the screen with an orb, live words and the key being held.",
            surface: .classicPill,
            stage: classicStage,
            placement: .bottomCenter,
            extra: spokenWords(from: 0.0, every: 0.2).prefix(6).map { $0 }
        ),
        labsLoop(
            id: "meeting-notch",
            label: "Meeting ears",
            caption: "During a call, the notch shows a record dot, the time and the mic.",
            alt: "Two small ears beside the notch: a red dot with the time on one side, the microphone on the other.",
            surface: .meetingNotch,
            stage: notchStage,
            placement: .topCenter,
            state: .idle,
            voice: .meeting
        ),
    ]

    /// Labs indicators with no native clip, and why.
    static let uncaptured: [String: String] = [
        "meeting-screenEdge": "The classic screen-edge meeting companion is a WKWebView (WebMeetingCompanionController), not a native view; with the Glass layout the screen-edge meeting indicator is the Glass pill, filmed as `meeting`.",
    ]

    static var all: [IndicatorClipScenario] { glassPill + labs }
}
