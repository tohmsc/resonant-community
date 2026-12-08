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
                TimelineView(.animation) { context in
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

    /// True when the issue drop renders a clickable control (fix button or dismiss button).
    var isInteractive: Bool {
        solution != nil || showsDismiss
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
        activeModelDownloadTarget: (id: String, name: String, isDownloaded: Bool, sizeLabel: String)? = nil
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
            message: shortMessage(card.title, subtype: subtype),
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

        case .downloadingForNext(_, let modelName, let progress, let currentModelName):
            return GlassPillIssue(
                message: "Downloading \(modelName) for next",
                detail: currentModelName.map { "Continuing with \($0)" },
                solution: nil,
                progress: progress,
                isIndeterminateProgress: progress == nil,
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

    /// The drop's size: one line of message (two for a long one) over optional detail, progress, and fixes.
    static let font = NSFont.systemFont(ofSize: 12, weight: .medium)
    static let detailFont = NSFont.systemFont(ofSize: 11, weight: .regular)
    static let lineHeight: CGFloat = 15
    static let detailHeight: CGFloat = 16
    static let progressRowHeight: CGFloat = 18
    /// The widest the message may run: the menu less its padding, the rows'
    /// insets, and the hazard's slot.
    static var messageWidth: CGFloat {
        GlassPillMenuGeometry.width - 2 * GlassPillMenuGeometry.padding - 2 * GlassPillMenuGeometry.rowInset
            - GlassPillMetrics.disc - GlassPillMetrics.gap
    }

    var lines: Int {
        let bounds = (message as NSString).boundingRect(
            with: CGSize(width: Self.messageWidth, height: 200),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: Self.font]
        )
        let natural = ceil(Self.font.ascender - Self.font.descender + Self.font.leading)
        return min(2, max(1, Int((bounds.height / natural).rounded())))
    }

    var messageRowHeight: CGFloat {
        GlassPillMenuGeometry.rowHeight + CGFloat(lines - 1) * Self.lineHeight
    }

    var hasProgressRow: Bool {
        progress != nil || isIndeterminateProgress
    }

    var hasButtonRow: Bool {
        solution != nil || secondarySolution != nil || showsDismiss
    }

    private static func buttonWidth(for solution: Solution) -> CGFloat {
        let labelWidth = ceil((solution.label as NSString).size(withAttributes: [.font: Self.buttonFont]).width)
        let iconWidth: CGFloat = solution.icon == nil ? 0 : 14
        return labelWidth + iconWidth + 2 * GlassPillMetrics.gap
    }

    /// The drop hugs what it says, up to the menu's 233 (or slightly wider when
    /// pairing two actions + dismiss): a short problem gets a small drop.
    var size: CGSize {
        let chrome = 2 * GlassPillMenuGeometry.padding + 2 * GlassPillMenuGeometry.rowInset
        let hasSeparateProgressAndButtons = hasProgressRow && hasButtonRow
        let detailRowHeight: CGFloat = (detail?.isEmpty == false) ? Self.detailHeight : 0
        let progressHeight: CGFloat = hasSeparateProgressAndButtons ? Self.progressRowHeight : 0
        let actionRowHeight: CGFloat = (hasProgressRow || hasButtonRow) ? GlassPillMenuGeometry.rowHeight : 0

        let text = (message as NSString).boundingRect(
            with: CGSize(width: Self.messageWidth, height: 200),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: Self.font]
        ).width
        let detailTextWidth: CGFloat = if let detail, !detail.isEmpty {
            ceil((detail as NSString).size(withAttributes: [.font: Self.detailFont]).width)
        } else {
            0
        }

        let primaryFixWidth: CGFloat = solution.map(Self.buttonWidth) ?? 0
        let secondaryFixWidth: CGFloat = secondarySolution.map(Self.buttonWidth) ?? 0
        let buttonsWidth: CGFloat = {
            var total = primaryFixWidth
            if secondaryFixWidth > 0 {
                total += (total > 0 ? GlassPillMetrics.gap : 0) + secondaryFixWidth
            }
            if showsDismiss {
                total += (total > 0 ? GlassPillMetrics.gap : 0) + GlassPillMetrics.disc
            }
            return total
        }()
        let progressWidth: CGFloat = hasProgressRow
            ? GlassPillIssueProgress.width + (!hasButtonRow && showsDismiss ? (GlassPillMetrics.gap + GlassPillMetrics.disc) : 0)
            : 0
        let controlsWidth = max(buttonsWidth, progressWidth)

        let maxAllowedMenuWidth: CGFloat = secondarySolution != nil
            ? min(300, max(GlassPillMenuGeometry.width, ceil(controlsWidth) + Self.measureSlack + chrome))
            : GlassPillMenuGeometry.width
        let maxContentWidth = (detail != nil || secondarySolution != nil || hasSeparateProgressAndButtons)
            ? (maxAllowedMenuWidth - chrome)
            : Self.messageWidth

        let content = min(
            maxContentWidth,
            ceil(max(text, detailTextWidth, controlsWidth)) + Self.measureSlack
        )
        let computedWidth = lines > 1
            ? maxAllowedMenuWidth
            : min(maxAllowedMenuWidth, chrome + content)
        return CGSize(
            width: computedWidth,
            height: messageRowHeight + detailRowHeight + progressHeight + actionRowHeight + 2 * GlassPillMenuGeometry.padding
        )
    }

    static let buttonFont = NSFont.systemFont(ofSize: 11, weight: .semibold)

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
    static let measureSlack: CGFloat = 5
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

/// Compact monochrome close button paired with meeting issues/warnings so the
/// user can dismiss a drop explicitly without getting stuck.
struct GlassPillDismissButton: View {
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(palette.fixText)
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
        .accessibilityLabel("Dismiss")
    }
}

/// How far a model download has got, in place of a button.
struct GlassPillIssueProgress: View {
    let progress: Double

    /// The track is a golden step of the menu: 89, and as thick as the padding.
    static let trackWidth: CGFloat = 89
    static let trackHeight: CGFloat = GlassPillMenuGeometry.padding
    /// "100%" and the track, for sizing the drop.
    static var width: CGFloat {
        ceil(("100%" as NSString).size(withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)]).width)
            + GlassPillMetrics.gap + trackWidth
    }

    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        let p = min(max(progress, 0), 1)
        HStack(spacing: GlassPillMetrics.gap) {
            Text("\(Int((p * 100).rounded()))%")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(palette.progressLabel)
            ZStack(alignment: .leading) {
                Capsule(style: .continuous).fill(palette.progressTrack)
                Capsule(style: .continuous)
                    .fill(palette.progressFill)
                    .frame(width: max(Self.trackHeight, Self.trackWidth * p))
            }
            .frame(width: Self.trackWidth, height: Self.trackHeight)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Download progress")
        .accessibilityValue("\(Int((p * 100).rounded())) percent")
    }
}

/// Indeterminate monochrome progress track while a newly switched model warms up.
struct GlassPillIndeterminateProgress: View {
    static let trackWidth: CGFloat = GlassPillIssueProgress.trackWidth
    static let trackHeight: CGFloat = GlassPillIssueProgress.trackHeight

    @Environment(\.glassPillPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous).fill(palette.progressTrack)
                    Capsule(style: .continuous)
                        .fill(palette.progressFill.opacity(0.65))
                        .frame(width: Self.trackWidth * 0.45)
                }
            } else {
                TimelineView(.animation) { context in
                    let period = 1.25
                    let t = context.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: period) / period
                    let barWidth = Self.trackWidth * 0.36
                    let travel = Self.trackWidth + barWidth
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
            }
        }
        .frame(width: Self.trackWidth, height: Self.trackHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading speech model")
    }
}
