import AppKit
import SwiftUI

// Two states of the Glass pill that grow out of its parts rather than
// replacing them: the Resonant mark turning in the logo disc while the model
// works, and a problem shown as a hazard in the right disc with its fix in a
// drop. Sizes come from `GlassPillMetrics`.

// MARK: - Processing: the Resonant mark

/// While the model works the maker's logo gives way to the Resonant mark
/// as the menu bar draws it (one dot, six around it), and the six light in
/// turn, clockwise, around the centre dot. They spiral out of the
/// centre dot as the work starts and back into it when it ends, then the
/// maker's logo returns.
enum GlassPillProcessingMark {
    struct Ring: Equatable {
        /// In the mark's own 32 box.
        let radius: CGFloat
        let count: Int
        let dot: CGFloat
        /// The logo's own shading, used at rest and under Reduce Motion.
        let opacity: Double
        /// While turning: the dot at the head of the ring, and the rest of it.
        /// Nil for a ring that holds still (in the logo's shading).
        let head: Double?
        let tail: Double
    }

    /// The menu bar mark (`StatusItemGlyph.idleRings`): one dot with six
    /// around it, in the same proportions (0.45 and 0.295 of the ring's reach).
    static let rings: [Ring] = [
        Ring(radius: 0, count: 1, dot: 4.5, opacity: 1, head: nil, tail: 1),
        // The six carry the motion: each lights in turn, clockwise, and
        // fades behind the one after it. They do not move.
        Ring(radius: 10, count: 6, dot: 2.95, opacity: 0.85, head: 1, tail: 0.24),
    ]

    /// How quickly the tail fades behind the head (higher is shorter).
    static let tailFalloff: Double = 2.4

    /// The mark's ink runs as wide as the widest maker mark (NVIDIA's 15), so
    /// the disc does not change weight when one gives way to the other.
    static let inkSize: CGFloat = GlassPillMetrics.glyph
    static var scale: CGFloat {
        let outer = rings.last!
        return inkSize / (2 * (outer.radius + outer.dot))
    }

    /// One clockwise turn.
    static let period: Double = 1.2
    /// Logo to mark, and back.
    static let enterDuration: Double = 0.26
    static let exitDuration: Double = 0.20
    /// Reduce Motion: a plain cross-fade.
    static let steadyDuration: Double = 0.14

    struct Dot: Equatable {
        /// From the disc's centre, y down.
        var centre: CGPoint
        var radius: CGFloat
        var opacity: Double
    }

    struct Frame: Equatable {
        var vendorOpacity: Double
        var vendorScale: CGFloat
        var dots: [Dot]

        static let logo = Frame(vendorOpacity: 1, vendorScale: 1, dots: [])
    }

    private static func clamp(_ x: Double) -> Double { min(max(x, 0), 1) }
    private static func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = clamp((x - a) / (b - a))
        return t * t * (3 - 2 * t)
    }

    /// How far the disc has gone from the maker's logo (0) to the turning
    /// mark (1), `elapsed` seconds after the work started or ended, starting
    /// from `from` (where it was when that happened).
    static func gather(
        from: Double,
        working: Bool,
        elapsed: Double,
        reduceMotion: Bool,
        duration: Double? = nil
    ) -> Double {
        let from = clamp(from)
        if reduceMotion {
            let span = max(duration ?? steadyDuration, 0.001)
            let t = clamp(elapsed / span)
            return working ? from + (1 - from) * t : from * (1 - t)
        }
        if working {
            let span = max(duration ?? enterDuration, 0.001)
            return from + (1 - from) * smooth(0, 1, elapsed / span)
        }
        let span = max(duration ?? exitDuration, 0.001)
        return from * (1 - smooth(0, 1, elapsed / span))
    }

    static func isSettled(
        working: Bool,
        elapsed: Double,
        reduceMotion: Bool,
        duration: Double? = nil
    ) -> Bool {
        let span = duration ?? (reduceMotion ? steadyDuration : (working ? enterDuration : exitDuration))
        return elapsed >= span
    }

    /// Canonical `1 + 6` Resonant dot mark at rest in polar coordinates around `(0, 0)`.
    static func resonantDots(scale: CGFloat = GlassPillProcessingMark.scale) -> [Dot] {
        var result: [Dot] = []
        for (index, ring) in rings.enumerated() {
            if index == 0 {
                result.append(Dot(centre: .zero, radius: ring.dot * scale, opacity: ring.opacity))
                continue
            }
            for k in 0..<ring.count {
                let angle = Double(k) / Double(ring.count) * 2 * .pi - .pi / 2
                result.append(Dot(
                    centre: CGPoint(
                        x: CGFloat(cos(angle)) * ring.radius * scale,
                        y: CGFloat(sin(angle)) * ring.radius * scale
                    ),
                    radius: ring.dot * scale,
                    opacity: ring.opacity
                ))
            }
        }
        return result
    }

    /// How far the rings have turned at `time`, in radians, clockwise on screen.
    /// Still under Reduce Motion.
    static func angle(time: TimeInterval, reduceMotion: Bool) -> Double {
        guard !reduceMotion else { return 0 }
        return time.truncatingRemainder(dividingBy: period) / period * 2 * .pi
    }

    /// One frame of the disc. `steady` (Reduce Motion) draws the logo's own
    /// still shading and only cross-fades.
    static func frame(gather: Double, angle: Double, steady: Bool) -> Frame {
        let g = clamp(gather)
        guard g > 0.001 else { return .logo }
        let s = scale
        let away = steady ? g : smooth(0, 0.5, g)
        var dots: [Dot] = []
        for (index, ring) in rings.enumerated() {
            if index == 0 {
                let shown = steady ? g : smooth(0.15, 0.55, g)
                dots.append(Dot(
                    centre: .zero,
                    radius: ring.dot * s * (steady ? 1 : 0.6 + 0.4 * shown),
                    opacity: ring.opacity * shown
                ))
                continue
            }
            // The rings leave the centre dot, spiralling out clockwise, and
            // ease to rest on their own radius.
            let outT = steady ? 1 : clamp((g - 0.25) / 0.75)
            let out = 1 - pow(1 - outT, 3)
            let shown = steady ? g : smooth(0.25, 0.7, g)
            let swirl = steady ? 0 : (1 - out) * .pi * 0.75 * Double(index)
            // Which of the ring's dots the light has reached, 0…1 round the ring.
            let phase = angle / (2 * .pi)
            for k in 0..<ring.count {
                let local = Double(k) / Double(ring.count) * 2 * .pi
                let a = local - .pi / 2 - swirl
                // The head leads, clockwise; its tail fades behind it.
                let lag = phase - Double(k) / Double(ring.count)
                let behind = lag - lag.rounded(.down)
                let lit: Double = if steady {
                    ring.opacity
                } else if let head = ring.head {
                    ring.tail + (head - ring.tail) * pow(1 - behind, Self.tailFalloff)
                } else {
                    ring.tail
                }
                dots.append(Dot(
                    centre: CGPoint(x: cos(a) * ring.radius * s * out, y: sin(a) * ring.radius * s * out),
                    radius: ring.dot * s,
                    opacity: lit * shown
                ))
            }
        }
        return Frame(vendorOpacity: 1 - away, vendorScale: steady ? 1 : 1 - 0.15 * away, dots: dots)
    }
}

/// The logo disc's mark: the maker's logo, or the Resonant mark turning
/// while the model works.
struct GlassPillDiscMark: View {
    let vendor: SpeechModelVendor
    var isWorking = false
    /// A fixed frame (snapshots and previews); nil follows `isWorking`.
    var fixedFrame: GlassPillProcessingMark.Frame? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.glassPillPalette) private var palette
    @State private var changedAt: Date?
    @State private var changedFrom: Double = 0
    @State private var isExiting = false

    var body: some View {
        Group {
            if let fixedFrame {
                Self.draw(vendor: vendor, frame: fixedFrame, ink: palette.ink)
            } else if isWorking || isExiting {
                let interval = SystemLoadMonitor.shared.level.animationInterval(1.0 / 30.0)
                TimelineView(.animation(minimumInterval: interval, paused: reduceMotion && !isExiting)) { context in
                    Self.draw(vendor: vendor, frame: frame(at: context.date), ink: palette.ink)
                }
            } else {
                Self.draw(vendor: vendor, frame: .logo, ink: palette.ink)
            }
        }
        .onChange(of: isWorking) { _, working in changed(to: working) }
        .onAppear { if isWorking { changed(to: true) } }
    }

    private func gather(at date: Date) -> Double {
        guard let changedAt else { return isWorking ? 1 : 0 }
        return GlassPillProcessingMark.gather(
            from: changedFrom,
            working: isWorking,
            elapsed: date.timeIntervalSince(changedAt),
            reduceMotion: reduceMotion
        )
    }

    private func frame(at date: Date) -> GlassPillProcessingMark.Frame {
        GlassPillProcessingMark.frame(
            gather: gather(at: date),
            angle: GlassPillProcessingMark.angle(time: date.timeIntervalSinceReferenceDate, reduceMotion: reduceMotion),
            steady: reduceMotion
        )
    }

    private func changed(to working: Bool) {
        let now = Date()
        changedFrom = changedAt == nil ? (working ? 0 : 1) : gather(at: now)
        changedAt = now
        guard !working else { isExiting = false; return }
        isExiting = true
        // The rings have gone back into the centre dot: stop the clock.
        let duration = reduceMotion ? GlassPillProcessingMark.steadyDuration : GlassPillProcessingMark.exitDuration
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(duration + 0.05))
            if !isWorking { isExiting = false }
        }
    }

    static func draw(
        vendor: SpeechModelVendor,
        frame: GlassPillProcessingMark.Frame,
        ink: Color = GlassPillPalette.darkHud.ink
    ) -> some View {
        ZStack {
            if frame.vendorOpacity > 0.001 {
                GlassPillVendorMark(vendor: vendor)
                    .scaleEffect(frame.vendorScale)
                    .opacity(frame.vendorOpacity)
            }
            if !frame.dots.isEmpty {
                Canvas { graphics, size in
                    let mid = CGPoint(x: size.width / 2, y: size.height / 2)
                    for dot in frame.dots where dot.opacity > 0.002 {
                        let rect = CGRect(
                            x: mid.x + dot.centre.x - dot.radius,
                            y: mid.y + dot.centre.y - dot.radius,
                            width: 2 * dot.radius,
                            height: 2 * dot.radius
                        )
                        graphics.fill(Path(ellipseIn: rect), with: .color(ink.opacity(dot.opacity)))
                    }
                }
                .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
                .accessibilityHidden(true)
            }
        }
        .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
    }
}

// MARK: - Problems: the hazard and its fix

/// A problem as the Glass pill shows it: one plain line and one way out,
/// drawn in a drop that grows out of the hazard in the right disc. Built from
/// the same guidance as the other layouts' error cards
/// (`notchIssuePresentation`), and its fixes are the same actions.
struct GlassPillIssue: Equatable, Sendable {
    enum Fix: Equatable, Sendable {
        /// Run the failed dictation's saved audio again.
        case retry
        /// Retry starting a failed meeting recording.
        case retryMeeting
        /// Accept a detected meeting prompt from the indicator.
        case startDetectedMeeting
        /// The error card's own fix (`AppState.performNotchIssueFix`).
        case standard
        /// Switch to another microphone, as the mic menu does.
        case useMic(id: String)
        /// Copy the saved unconfirmed/failed dictation to the clipboard.
        case copyDictation
        /// Switch to an already-available fallback model (and optionally retry audio).
        case switchModel(id: String, retryPendingAudio: Bool)
        /// Confirm downloading a missing model.
        case downloadModel(id: String)
        /// Dismiss a model-switch status prompt.
        case cancelModelSwitch
    }

    struct Solution: Equatable, Sendable {
        let label: String
        let fix: Fix
        var icon: String? = nil
    }

    /// What went wrong, in one short line (two at most for a long one).
    let message: String
    /// Optional reassurance / contextual line (e.g., quoted snippet or download size).
    var detail: String? = nil
    let solution: Solution?
    var secondarySolution: Solution? = nil
    /// A model download under way, 0…1: shown in place of a button.
    var progress: Double? = nil
    /// An indeterminate model warm-up / loading bar.
    var isIndeterminateProgress: Bool = false
    /// Meeting issues/warnings and recoverable prompts include an inline dismiss (`×`).
    var showsDismiss: Bool = false
    /// Keeps the drop open by default without needing pointer hover.
    var staysOpen: Bool = false

    /// True when the issue drop renders a clickable control (a footer tile or the corner dismiss).
    var isInteractive: Bool {
        hasActionTiles || showsDismiss
    }

    static func makeDetectedMeeting(
        title: String?,
        appName: String?,
        continuableTitle: String?
    ) -> GlassPillIssue {
        let cleanContinuing = continuableTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanContinuing, !cleanContinuing.isEmpty {
            return GlassPillIssue(
                message: "Continue “\(cleanContinuing)”?",
                solution: Solution(label: "Continue", fix: .startDetectedMeeting),
                showsDismiss: true
            )
        }
        let cleanApp = appName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let message: String = if let cleanApp, !cleanApp.isEmpty {
            "Record \(cleanApp) meeting?"
        } else if let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanTitle.isEmpty {
            "Record \(cleanTitle)?"
        } else {
            "Record meeting?"
        }
        return GlassPillIssue(
            message: message,
            solution: Solution(label: "Record", fix: .startDetectedMeeting),
            showsDismiss: true
        )
    }

    static func make(
        message: String,
        subtype: NotchOverlayState.ErrorSubtype?,
        offersRetry: Bool,
        offersMeetingRetry: Bool = false,
        showsDismiss: Bool = false,
        download: IndicatorModelTransferState? = nil,
        mics: [MicSwitcherOption] = [],
        pasteRecovery: PasteRecoveryContext? = nil,
        fallbackModel: ModelSwitchFallbackOption? = nil,
        activeModelDownloadTarget: (id: String, name: String, isDownloaded: Bool, sizeLabel: String)? = nil,
        isRecordingActive: Bool = false
    ) -> GlassPillIssue {
        if subtype == .paste, let pasteRecovery {
            let copyLabel = pasteRecovery.didUserExplicitlyCopy ? "Copied" : "Copy"
            let copyIcon = pasteRecovery.didUserExplicitlyCopy ? "checkmark" : "doc.on.clipboard"
            let secondary: Solution? = pasteRecovery.needsAccessibilitySettings
                ? Solution(label: "Open Settings", fix: .standard)
                : nil
            return GlassPillIssue(
                message: pasteRecovery.headline,
                detail: pasteRecovery.detailLine,
                solution: Solution(label: copyLabel, fix: .copyDictation, icon: copyIcon),
                secondarySolution: secondary,
                showsDismiss: true,
                staysOpen: true
            )
        }

        // The model is still on its way: what it is doing, and how far along.
        if subtype == .model, let download {
            let fallbackSolution = fallbackModel.map {
                Solution(label: "Use \($0.name)", fix: .switchModel(id: $0.id, retryPendingAudio: offersRetry))
            }
            return GlassPillIssue(
                message: download.statusText,
                detail: download.detailText,
                solution: fallbackSolution,
                progress: download.isLoading ? nil : download.progress,
                isIndeterminateProgress: download.isLoading,
                showsDismiss: showsDismiss || fallbackSolution != nil,
                staysOpen: fallbackSolution != nil
            )
        }
        if subtype == .model || message.lowercased().contains("model"),
           let downloading = DictationModelDownloadGuidance.parseDownloading(message) {
            let name = downloading.modelName.map { "Downloading \($0)" } ?? "Downloading the model"
            let fallbackSolution = fallbackModel.map {
                Solution(label: "Use \($0.name)", fix: .switchModel(id: $0.id, retryPendingAudio: offersRetry))
            }
            return GlassPillIssue(
                message: name,
                solution: fallbackSolution,
                progress: downloading.percent.map { Double($0) / 100 } ?? 0,
                showsDismiss: showsDismiss || fallbackSolution != nil,
                staysOpen: fallbackSolution != nil
            )
        }

        let card = notchIssuePresentation(message: message, subtype: subtype, offersRetry: offersRetry)
        if subtype == .model {
            if offersRetry, let fallbackModel {
                return GlassPillIssue(
                    message: shortMessage(card.title, subtype: subtype),
                    detail: "Saved audio ready to transcribe",
                    solution: Solution(label: "Use \(fallbackModel.name)", fix: .switchModel(id: fallbackModel.id, retryPendingAudio: true)),
                    secondarySolution: Solution(label: "Try again", fix: .retry),
                    showsDismiss: true,
                    staysOpen: true
                )
            }
            if let target = activeModelDownloadTarget, !target.isDownloaded {
                let secondary = fallbackModel.map {
                    Solution(label: "Use \($0.name)", fix: .switchModel(id: $0.id, retryPendingAudio: false))
                }
                let dlLabel = (secondary == nil && !target.sizeLabel.isEmpty)
                    ? "Download (\(target.sizeLabel))"
                    : "Download"
                let detailText = target.sizeLabel.isEmpty
                    ? "Download required before dictating"
                    : "\(target.sizeLabel) required before dictating"
                return GlassPillIssue(
                    message: "\(target.name) isn’t downloaded",
                    detail: detailText,
                    solution: Solution(label: dlLabel, fix: .downloadModel(id: target.id), icon: "arrow.down.circle"),
                    secondarySolution: secondary,
                    showsDismiss: true,
                    staysOpen: true
                )
            }
            if let fallbackModel {
                return GlassPillIssue(
                    message: shortMessage(card.title, subtype: subtype),
                    detail: card.detail,
                    solution: Solution(label: "Use \(fallbackModel.name)", fix: .switchModel(id: fallbackModel.id, retryPendingAudio: false)),
                    secondarySolution: Solution(label: "Open Models", fix: .standard),
                    showsDismiss: true,
                    staysOpen: true
                )
            }
        }

        return GlassPillIssue(
            message: isRecordingActive
                ? recordingMessage(card.title, subtype: subtype, rawMessage: message)
                : shortMessage(card.title, subtype: subtype),
            solution: solution(
                card,
                subtype: subtype,
                message: message,
                offersMeetingRetry: offersMeetingRetry,
                mics: mics
            ),
            showsDismiss: showsDismiss
        )
    }

    static func makeModelStatus(_ status: PillModelStatus) -> GlassPillIssue {
        switch status.kind {
        case .warmingWhileListening(_, let modelName):
            return GlassPillIssue(
                message: "Warming up \(modelName)…",
                detail: "Keep talking — keeps recording seamlessly",
                solution: nil,
                showsDismiss: false,
                staysOpen: false
            )

        case .bufferingAtStop(_, let modelName, let isDownloading, let progress, let fallback):
            let title = isDownloading ? "Downloading \(modelName)…" : "Warming up \(modelName)…"
            let detail = fallback != nil
                ? "Audio saved · switch anytime"
                : "Audio saved · transcribing next"
            let fallbackSolution = fallback.map {
                Solution(label: "Use \($0.name)", fix: .switchModel(id: $0.id, retryPendingAudio: false))
            }
            return GlassPillIssue(
                message: title,
                detail: detail,
                solution: fallbackSolution,
                progress: isDownloading ? progress : nil,
                isIndeterminateProgress: !isDownloading || progress == nil,
                showsDismiss: false,
                staysOpen: true
            )

        case .needsDownload(let modelID, let modelName, let sizeLabel, let duringRecording, let fallback):
            let secondary = duringRecording
                ? nil
                : fallback.map { Solution(label: "Use \($0.name)", fix: .switchModel(id: $0.id, retryPendingAudio: false)) }
            let dlLabel = (secondary == nil && !sizeLabel.isEmpty)
                ? "Download (\(sizeLabel))"
                : "Download"
            let detailText: String = if duringRecording, let fallback {
                sizeLabel.isEmpty
                    ? "Keeps recording with \(fallback.name)"
                    : "\(sizeLabel) · keeps recording with \(fallback.name)"
            } else if !sizeLabel.isEmpty {
                "\(sizeLabel) required before use"
            } else {
                "Download required before use"
            }
            return GlassPillIssue(
                message: "\(modelName) isn’t downloaded",
                detail: detailText,
                solution: Solution(label: dlLabel, fix: .downloadModel(id: modelID), icon: "arrow.down.circle"),
                secondarySolution: secondary,
                showsDismiss: true,
                staysOpen: true
            )

        case .unavailable(let modelName, let detail, let fallback):
            return GlassPillIssue(
                message: "\(modelName) unavailable",
                detail: detail,
                solution: fallback.map {
                    Solution(label: "Use \($0.name)", fix: .switchModel(id: $0.id, retryPendingAudio: false))
                },
                showsDismiss: true,
                staysOpen: true
            )

        case .downloadingForNext(_, let modelName, let isLoading, let progress, let currentModelName):
            return GlassPillIssue(
                message: isLoading ? "Loading \(modelName) for next" : "Downloading \(modelName) for next",
                detail: currentModelName.map { "Continuing with \($0)" },
                solution: nil,
                progress: isLoading ? nil : progress,
                isIndeterminateProgress: isLoading || progress == nil,
                showsDismiss: true,
                staysOpen: false
            )
        }
    }

    private static func shortMessage(_ title: String, subtype: NotchOverlayState.ErrorSubtype?) -> String {
        if subtype == .meetingSystemAudio {
            return "Not hearing the other side"
        }
        switch title {
        case "Turn on Resonant under Microphone", "Microphone access needed":
            return "Microphone access is off"
        case "Copied — ⌘V to paste":
            return "Copied. Press ⌘V to paste"
        case "Can't auto-paste":
            return "Couldn’t paste here"
        case "Model not ready":
            return "The model isn’t ready"
        default:
            return title
        }
    }

    /// A warning while a meeting keeps recording. The first words say the
    /// recording is still running, so a hazard never reads as "stopped".
    /// Two lines at most: device names are shortened to fit.
    private static func recordingMessage(
        _ title: String,
        subtype: NotchOverlayState.ErrorSubtype?,
        rawMessage: String
    ) -> String {
        switch subtype {
        case .meetingSystemAudio:
            if rawMessage.lowercased().contains("not hearing") {
                return "Still recording. No call audio detected"
            }
            return "Recording you, not others"
        case .microphone:
            if let device = DictationMicrophoneGuidance.silentMicrophoneDeviceName(in: rawMessage) {
                if device == "your microphone" {
                    return "Still recording. No sound from your mic"
                }
                let compact = MicLabelFormatter.compactName(device)
                return "Still recording. No sound from \(compact.isEmpty ? device : compact)"
            }
            let short = shortMessage(title, subtype: subtype)
            if short == "Microphone access is off" || title == "No microphone found" {
                return short
            }
            if rawMessage.lowercased().contains("isn't responding")
                || rawMessage.lowercased().contains("isn’t responding") {
                return "Still recording. Mic isn’t responding"
            }
            return short
        default:
            return shortMessage(title, subtype: subtype)
        }
    }

    private static func solution(
        _ card: NotchIssuePresentation,
        subtype: NotchOverlayState.ErrorSubtype?,
        message: String,
        offersMeetingRetry: Bool,
        mics: [MicSwitcherOption]
    ) -> Solution? {
        if card.performsRetry { return Solution(label: "Try again", fix: .retry) }
        if offersMeetingRetry {
            let lowered = message.lowercased()
            let isMicPermission = lowered.contains("permission")
                || lowered.contains("privacy")
                || lowered.contains("enable")
                || lowered.contains("microphone access")
            if subtype == .microphone,
               !isMicPermission,
               let other = otherMic(mics, avoiding: message) {
                let name = MicLabelFormatter.compactName(other.name, maxCharacters: 18)
                return Solution(label: "Use \(name.isEmpty ? other.name : name)", fix: .useMic(id: other.id))
            }
            let canRetryMeeting = subtype != .model
                && subtype != .meetingSystemAudio
                && !isMicPermission
                && !lowered.contains("no microphone")
                && !lowered.contains("no input device")
            if canRetryMeeting {
                return Solution(label: "Try again", fix: .retryMeeting)
            }
        }
        guard let label = card.actionLabel else { return nil }
        switch label {
        case "Change Mic", "Choose Mic", "Check Mic":
            // A mic that gave nothing: the default way out is another mic.
            if subtype == .microphone, let other = otherMic(mics, avoiding: message) {
                let name = MicLabelFormatter.compactName(other.name, maxCharacters: 18)
                return Solution(label: "Use \(name.isEmpty ? other.name : name)", fix: .useMic(id: other.id))
            }
            return Solution(label: label, fix: .standard)
        case "Models":
            return Solution(label: "Open Models", fix: .standard)
        case "Settings":
            return Solution(label: "Open Settings", fix: .standard)
        default:
            return Solution(label: label, fix: .standard)
        }
    }

    /// The first mic you could switch to that is not the one that failed.
    static func otherMic(_ mics: [MicSwitcherOption], avoiding message: String) -> MicSwitcherOption? {
        let lowered = message.lowercased()
        return mics.first { !$0.isSelected && !lowered.contains($0.name.lowercased()) }
    }

    // MARK: Layout

    /// Every measure of the drop, shared by the view and its tests. The
    /// footer tiles sit one gutter inside the drop, so their corner is the
    /// drop's less that gutter: 13 − 5 = 8, concentric.
    enum LayoutMetrics {
        static let footerGutter: CGFloat = 5
        static let tileCornerRadius: CGFloat = GlassPillMenuGeometry.cornerRadius - footerGutter
        static let tileHeight: CGFloat = 34
        static let tileGap: CGFloat = 5
        /// Inside a tile: the label's side padding, and an icon's slot and gap.
        static let tileHorizontalPadding: CGFloat = 10
        static let tileIconWidth: CGFloat = 14
        static let tileIconSpacing: CGFloat = 5

        static let headerHorizontalInset: CGFloat = 12
        static let headerTopInset: CGFloat = 11
        /// Under the text or the track when there are no tiles.
        static let infoBottomInset: CGFloat = 11
        static let detailGap: CGFloat = 3
        static let detailLineHeight: CGFloat = 14
        static let maxMessageLines = 2
        static let maxDetailLines = 2
        static let progressGap: CGFloat = 8
        static let progressTrackHeight: CGFloat = GlassPillIssueProgress.trackHeight
        /// Between the percentage and the text that shares its row.
        static let percentGap: CGFloat = 8
        /// Between the text (or the track) and the tiles.
        static let actionGap: CGFloat = 10

        /// The corner `×`: its hit area, the disc it shows on hover, and how
        /// far the hit area sits from the drop's top and trailing edges.
        static let dismissHitSize: CGFloat = 24
        static let dismissHoverDisc: CGFloat = 22
        static let dismissEdgeInset: CGFloat = 6
        static let dismissClearance: CGFloat = 6
        /// What the `×` takes from the message's column: 24.
        static let dismissReservation: CGFloat =
            dismissEdgeInset + dismissHitSize + dismissClearance - headerHorizontalInset

        /// Never narrower than the listening pill it grew from.
        static let minWidth: CGFloat = GlassPillMetrics.listeningWidth
        static let maxWidth: CGFloat = 268
        /// Only two long actions may widen the drop this far.
        static let maxExpandedWidth: CGFloat = 300
    }

    static let font = NSFont.systemFont(ofSize: 12, weight: .medium)
    static let detailFont = NSFont.systemFont(ofSize: 11, weight: .regular)
    static let buttonFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
    static let percentFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    static let lineHeight: CGFloat = 15
    static let measureSlack: CGFloat = 2

    private static func naturalLineHeight(_ font: NSFont) -> CGFloat {
        font.ascender - font.descender + font.leading
    }

    /// "100%" in tabular digits: the percentage's slot never changes width.
    static let percentWidth: CGFloat = ceil(("100%" as NSString).size(withAttributes: [.font: percentFont]).width)

    private static func singleLineWidth(_ text: String, font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    private static func lineCount(_ text: String, font: NSFont, width: CGFloat, limit: Int) -> Int {
        let bounds = (text as NSString).boundingRect(
            with: CGSize(width: max(1, width), height: 400),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        return min(limit, max(1, Int((bounds.height / ceil(naturalLineHeight(font))).rounded())))
    }

    /// What a tile needs to show its label (and icon) whole.
    static func tileNaturalWidth(for solution: Solution) -> CGFloat {
        singleLineWidth(solution.label, font: buttonFont)
            + (solution.icon == nil ? 0 : LayoutMetrics.tileIconWidth + LayoutMetrics.tileIconSpacing)
            + 2 * LayoutMetrics.tileHorizontalPadding
    }

    var hasDetail: Bool {
        detail?.isEmpty == false
    }

    var hasProgressRow: Bool {
        progress != nil || isIndeterminateProgress
    }

    /// The footer: one tile per action. The dismiss is not part of it; it
    /// sits in the header's corner and never makes a row of its own.
    var hasActionTiles: Bool {
        solution != nil || secondarySolution != nil
    }

    /// The actions in the order their tiles are drawn.
    var actions: [Solution] {
        [solution, secondarySolution].compactMap { $0 }
    }

    /// The drop as it is drawn: its size, how its text wraps, and where each
    /// part sits. The view lays out from these numbers and nothing else.
    struct Layout: Equatable, Sendable {
        var size: CGSize
        var messageLines: Int
        var detailLines: Int
        /// The column the message wraps in: the drop less its insets, the
        /// `×` when there is one, and the percentage when it sits beside it.
        var messageColumnWidth: CGFloat
        /// The column the detail wraps in (less the percentage beside it).
        var detailColumnWidth: CGFloat
        /// A determinate download shows its percentage at the trailing end
        /// of the detail's first line, or of the message's when there is no
        /// detail (`percentInHeader`). Never a row of its own.
        var showsPercent: Bool
        var percentInHeader: Bool
        /// One width per tile, in the order of `actions`.
        var tileWidths: [CGFloat]

        var messageHeight: CGFloat { CGFloat(messageLines) * GlassPillIssue.lineHeight }
        var detailHeight: CGFloat { CGFloat(detailLines) * LayoutMetrics.detailLineHeight }

        /// The middle of each part, down from the drop's top edge.
        var messageCentreY: CGFloat = 0
        var detailCentreY: CGFloat = 0
        var progressCentreY: CGFloat = 0
        var tilesCentreY: CGFloat = 0
    }

    var layout: Layout {
        typealias M = LayoutMetrics
        let actions = actions
        let naturals = actions.map(Self.tileNaturalWidth)
        let tileChrome = 2 * M.footerGutter + CGFloat(max(0, naturals.count - 1)) * M.tileGap

        // Two tiles split the footer evenly while both labels fit that way
        // inside the widest drop; past that each takes what its label needs.
        let evenTilesWidth = CGFloat(naturals.count) * (naturals.max() ?? 0) + tileChrome
        let tilesWidth: CGFloat = naturals.isEmpty
            ? 0
            : (evenTilesWidth <= M.maxExpandedWidth ? evenTilesWidth : naturals.reduce(0, +) + tileChrome)
        let maxWidth = naturals.count > 1
            ? min(M.maxExpandedWidth, max(M.maxWidth, ceil(tilesWidth)))
            : M.maxWidth

        let textChrome = 2 * M.headerHorizontalInset
        let dismissReserve: CGFloat = showsDismiss ? M.dismissReservation : 0
        let showsPercent = progress != nil
        let percentInHeader = showsPercent && !hasDetail
        let percentReserve: CGFloat = showsPercent ? Self.percentWidth + M.percentGap : 0
        let headerReserve = dismissReserve + (percentInHeader ? percentReserve : 0)
        let detailReserve = percentInHeader ? 0 : percentReserve

        let messageNeeds = Self.singleLineWidth(message, font: Self.font) + Self.measureSlack + textChrome + headerReserve
        let detailNeeds: CGFloat = hasDetail
            ? Self.singleLineWidth(detail ?? "", font: Self.detailFont) + Self.measureSlack + textChrome + detailReserve
            : 0
        let width = min(maxWidth, ceil(max(M.minWidth, messageNeeds, detailNeeds, tilesWidth)))

        let messageColumn = width - textChrome - headerReserve
        let detailColumn = width - textChrome - detailReserve
        let messageLines = Self.lineCount(message, font: Self.font, width: messageColumn, limit: M.maxMessageLines)
        let detailLines = hasDetail
            ? Self.lineCount(detail ?? "", font: Self.detailFont, width: detailColumn, limit: M.maxDetailLines)
            : 0

        var result = Layout(
            size: .zero,
            messageLines: messageLines,
            detailLines: detailLines,
            messageColumnWidth: messageColumn,
            detailColumnWidth: detailColumn,
            showsPercent: showsPercent,
            percentInHeader: percentInHeader,
            tileWidths: Self.tileWidths(naturals: naturals, footerWidth: width - 2 * M.footerGutter)
        )

        var y = M.headerTopInset
        result.messageCentreY = y + result.messageHeight / 2
        y += result.messageHeight
        if hasDetail {
            y += M.detailGap
            result.detailCentreY = y + result.detailHeight / 2
            y += result.detailHeight
        }
        if hasProgressRow {
            y += M.progressGap
            result.progressCentreY = y + M.progressTrackHeight / 2
            y += M.progressTrackHeight
        }
        if hasActionTiles {
            y += M.actionGap
            result.tilesCentreY = y + M.tileHeight / 2
            y += M.tileHeight + M.footerGutter
        } else {
            y += M.infoBottomInset
        }
        result.size = CGSize(width: width, height: y)
        return result
    }

    /// Splits the footer between its tiles: evenly when every label fits
    /// that way, otherwise by what each label needs.
    private static func tileWidths(naturals: [CGFloat], footerWidth: CGFloat) -> [CGFloat] {
        guard !naturals.isEmpty else { return [] }
        let count = CGFloat(naturals.count)
        let inner = footerWidth - (count - 1) * LayoutMetrics.tileGap
        let even = inner / count
        if (naturals.max() ?? 0) <= even { return naturals.map { _ in even } }
        let total = naturals.reduce(0, +)
        if total <= inner {
            let spare = (inner - total) / count
            return naturals.map { $0 + spare }
        }
        return naturals.map { $0 * inner / total }
    }

    /// How many lines the message takes in its column: two at most.
    var lines: Int {
        layout.messageLines
    }

    /// The drop hugs what it says, from the pill's own width up to 268 (300
    /// for two long actions).
    var size: CGSize {
        layout.size
    }

    /// How much of the content shows while the drop grows to `full`: none
    /// until it is nearly wide and tall enough, all once it is.
    static func fit(drop: CGSize, full: CGSize) -> CGFloat {
        guard full.width > 0, full.height > 0 else { return 1 }
        func ramp(_ x: CGFloat, _ a: CGFloat, _ b: CGFloat) -> CGFloat {
            let t = min(max((x - a) / (b - a), 0), 1)
            return t * t * (3 - 2 * t)
        }
        return ramp(drop.width / full.width, 0.8, 0.95) * ramp(drop.height / full.height, 0.7, 0.92)
    }
}

/// The hazard in the right disc, centred on its ink rather than its box (a
/// triangle's weight sits low).
struct GlassPillHazard: View {
    /// The hazard on dark glass. On screen, use the palette's.
    static let color = GlassPillPalette.darkHud.hazard

    @Environment(\.glassPillPalette) private var palette

    @MainActor static let artwork: GlassPillMarkArtwork? = NSImage(
        systemSymbolName: "exclamationmark.triangle.fill",
        accessibilityDescription: nil
    )
    .flatMap { $0.withSymbolConfiguration(.init(pointSize: 48, weight: .medium)) }
    .flatMap { GlassPillMarkArtwork(image: $0, isTemplate: true) }

    /// The triangle runs as wide as a glyph.
    static let inkSize = GlassPillMetrics.glyph

    var body: some View {
        Group {
            if let artwork = Self.artwork {
                let placement = artwork.placement(inkSize: Self.inkSize)
                Image(nsImage: artwork.image)
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .foregroundStyle(palette.hazard)
                    .frame(width: placement.size.width, height: placement.size.height)
                    .offset(placement.offset)
            } else {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.hazard)
            }
        }
        .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
        .accessibilityHidden(true)
    }
}

/// The right disc while there is a problem. Hovering it brings the fix back
/// out; clicking it puts the fix away or brings it back.
struct GlassPillIssueSlot: View {
    let message: String
    var onHover: (Bool) -> Void = { _ in }
    var onToggle: () -> Void = {}

    var body: some View {
        GlassPillHazard()
            .contentShape(Circle())
            .onTapGesture(perform: onToggle)
            .overlay {
                AlwaysActiveHoverOverlay { hovering, _ in onHover(hovering) }
            }
            .accessibilityElement()
            .accessibilityLabel("Problem: \(message)")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: "Show fix", onToggle)
    }
}

/// The waveform with no voice to draw: its dots, dimmed.
struct GlassPillRestingBars: View {
    var opacity: Double = 0.34

    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        let color = palette.restingBar(opacity: opacity)
        Canvas { graphics, size in
            let midY = size.height / 2
            let rest = GlassPillMetrics.barRest
            for index in 0..<GlassPillMetrics.barCount {
                let x = GlassPillMetrics.barsInset
                    + CGFloat(index) * (GlassPillMetrics.barWidth + GlassPillMetrics.barGap)
                let rect = CGRect(x: x, y: midY - rest / 2, width: GlassPillMetrics.barWidth, height: rest)
                graphics.fill(Path(roundedRect: rect, cornerRadius: rest / 2), with: .color(color))
            }
        }
        .frame(width: GlassPillMetrics.waveformWidth, height: GlassPillMetrics.disc)
        .accessibilityHidden(true)
    }
}

/// The fix's button: one word or two, on a capsule as tall as a disc.
struct GlassPillFixButton: View {
    let label: String
    var icon: String? = nil
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.glassPillPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 9.5, weight: .semibold))
                        .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
                }
                Text(label)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(palette.fixText)
            .padding(.horizontal, GlassPillMetrics.gap)
            .frame(height: GlassPillMetrics.disc)
            .background(Capsule(style: .continuous).fill(isHovered ? palette.fixFillHover : palette.fixFill))
            .overlay(Capsule(style: .continuous).strokeBorder(palette.fixBorder, lineWidth: 0.5))
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in isHovered = hovering }
        }
        .clickableCursor()
        .accessibilityLabel(label)
    }
}

/// Circular inline Copy button inside the pill capsule for persistent paste errors.
struct GlassPillCopyButton: View {
    let copied: Bool
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.glassPillPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Image(systemName: copied ? "checkmark" : "doc.on.clipboard")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(copied ? palette.check : palette.fixText)
                .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
                .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
                .background(Circle().fill(isHovered ? palette.fixFillHover : palette.fixFill))
                .overlay(Circle().strokeBorder(palette.fixBorder, lineWidth: 0.5))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in isHovered = hovering }
        }
        .clickableCursor()
        .accessibilityLabel(copied ? "Copied to clipboard" : "Copy dictation to clipboard")
    }
}

/// A footer action in a problem's drop: a chunky tile one gutter inside the
/// drop, its corner concentric with the drop's. The first action is solid
/// (the ink inverted); a second one beside it is recessed into the glass.
struct GlassPillIssueActionTile: View {
    enum Prominence: Equatable, Sendable {
        case primary
        case secondary
    }

    let label: String
    var icon: String? = nil
    var prominence: Prominence = .primary
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.glassPillPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private typealias M = GlassPillIssue.LayoutMetrics

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: M.tileCornerRadius, style: .continuous)
        let isPrimary = prominence == .primary
        Button(action: action) {
            HStack(spacing: M.tileIconSpacing) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .semibold))
                        .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
                }
                Text(label)
                    .font(.system(size: 11.5, weight: isPrimary ? .semibold : .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(isPrimary ? palette.issueTileText : palette.primary)
            .padding(.horizontal, M.tileHorizontalPadding)
            .frame(maxWidth: .infinity)
            .frame(height: M.tileHeight)
            .background(shape.fill(fill(isPrimary: isPrimary)))
            .overlay {
                if !isPrimary {
                    shape.strokeBorder(palette.fixBorder, lineWidth: 0.5)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(GlassPillIssueTileButtonStyle(reduceMotion: reduceMotion))
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in isHovered = hovering }
        }
        .clickableCursor()
        .accessibilityLabel(label)
    }

    private func fill(isPrimary: Bool) -> Color {
        if isPrimary {
            return isHovered ? palette.issueTileFillHover : palette.issueTileFill
        }
        return isHovered ? palette.fixFillHover : palette.fixFill
    }
}

/// A tile gives a little under the pointer: it sinks a hair and dims. With
/// Reduce Motion it only dims.
private struct GlassPillIssueTileButtonStyle: ButtonStyle {
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.86 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// The quiet `×` in the top corner of a problem's drop: no chrome at rest, a
/// soft disc under the pointer, and a hit area larger than both.
struct GlassPillDismissButton: View {
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.glassPillPalette) private var palette

    private typealias M = GlassPillIssue.LayoutMetrics

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(isHovered ? palette.primary : palette.issueDetail)
                .frame(width: M.dismissHitSize, height: M.dismissHitSize)
                .background(
                    Circle()
                        .fill(isHovered ? palette.rowHover : .clear)
                        .frame(width: M.dismissHoverDisc, height: M.dismissHoverDisc)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in isHovered = hovering }
        }
        .clickableCursor()
        .accessibilityLabel("Dismiss")
    }
}

/// How far a model download has got. On its own it is a percentage and an
/// 89 pt track; in a problem's drop (`expandsToFill`) it is the track alone,
/// as wide as the drop's text, with the percentage drawn beside the detail.
struct GlassPillIssueProgress: View {
    let progress: Double
    var expandsToFill: Bool = false

    /// The track is a golden step of the menu: 89, and as thick as the padding.
    static let trackWidth: CGFloat = 89
    static let trackHeight: CGFloat = GlassPillMenuGeometry.padding
    /// "100%" and the track, for sizing the compact form.
    static var width: CGFloat {
        GlassPillIssue.percentWidth + GlassPillMetrics.gap + trackWidth
    }

    @Environment(\.glassPillPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let p = min(max(progress, 0), 1)
        Group {
            if expandsToFill {
                GeometryReader { proxy in
                    track(width: proxy.size.width, p: p)
                }
                .frame(maxWidth: .infinity)
                .frame(height: Self.trackHeight)
                .animation(reduceMotion ? nil : .linear(duration: 0.2), value: p)
            } else {
                HStack(spacing: GlassPillMetrics.gap) {
                    Text("\(Int((p * 100).rounded()))%")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(palette.progressLabel)
                    track(width: Self.trackWidth, p: p)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Download progress")
        .accessibilityValue("\(Int((p * 100).rounded())) percent")
    }

    private func track(width: CGFloat, p: Double) -> some View {
        ZStack(alignment: .leading) {
            Capsule(style: .continuous).fill(palette.progressTrack)
            Capsule(style: .continuous)
                .fill(palette.progressFill)
                .frame(width: max(Self.trackHeight, width * p))
        }
        .frame(width: width, height: Self.trackHeight)
    }
}

/// Indeterminate monochrome progress track while a newly switched model warms up.
struct GlassPillIndeterminateProgress: View {
    var expandsToFill: Bool = false

    static let trackWidth: CGFloat = GlassPillIssueProgress.trackWidth
    static let trackHeight: CGFloat = GlassPillIssueProgress.trackHeight

    @Environment(\.glassPillPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if expandsToFill {
                GeometryReader { proxy in
                    track(width: proxy.size.width)
                }
                .frame(maxWidth: .infinity)
            } else {
                track(width: Self.trackWidth)
            }
        }
        .frame(height: Self.trackHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading speech model")
    }

    @ViewBuilder
    private func track(width: CGFloat) -> some View {
        if reduceMotion {
            ZStack(alignment: .leading) {
                Capsule(style: .continuous).fill(palette.progressTrack)
                Capsule(style: .continuous)
                    .fill(palette.progressFill.opacity(0.65))
                    .frame(width: width * 0.45)
            }
            .frame(width: width, height: Self.trackHeight)
        } else {
            TimelineView(.animation) { context in
                let period = 1.25
                let t = context.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: period) / period
                let barWidth = width * 0.36
                let travel = width + barWidth
                let x = -barWidth + travel * t
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous).fill(palette.progressTrack)
                    Capsule(style: .continuous)
                        .fill(palette.progressFill)
                        .frame(width: barWidth, height: Self.trackHeight)
                        .offset(x: x)
                }
                .clipShape(Capsule(style: .continuous))
            }
            .frame(width: width, height: Self.trackHeight)
        }
    }
}
