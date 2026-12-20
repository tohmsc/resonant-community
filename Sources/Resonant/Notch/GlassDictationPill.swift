import AppKit
import os
import SwiftUI

// The Bottom Pill's "Glass" layout: who made the speech model on the left,
// a waveform that follows your voice in the middle, the state on the right.
//
// One geometry: every size is the one before it divided by the golden ratio
// (34 · 21 · 13 · 8), and the disc sits 6.5 from the edge so its curve shares
// a centre with the pill's (17 = 10.5 + 6.5).

enum GlassPillMetrics {
    static let height: CGFloat = 34
    static let disc: CGFloat = 21
    static let glyph: CGFloat = 13
    static let gap: CGFloat = 8
    static let inset: CGFloat = 6.5
    static let cornerRadius: CGFloat = 17
    /// A disc follows the pill's curve at 6.5; square-ended words need 13.
    static let textInset: CGFloat = glyph
    static let textTrailingPadding: CGFloat = textInset - inset

    static let barCount = 15
    static let barWidth: CGFloat = 2
    static let barGap: CGFloat = 3
    static let barRest: CGFloat = 2
    static let barMax: CGFloat = 20

    /// 15 bars, 2 wide, 3 apart: 72, with half a point of air either side,
    /// which brings the listening pill to 144 (34 × φ³).
    static let barsWidth = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * barGap
    static let barsInset: CGFloat = 0.5
    static let waveformWidth = barsWidth + 2 * barsInset
    static let listeningWidth = 2 * inset + 2 * disc + 2 * gap + waveformWidth
    /// While the model works the bars run out under a fade, so the pill is
    /// 89 wide (the listening pill's 144 divided by the golden ratio).
    static let workingWaveformWidth: CGFloat = 41.5
    static let workingTrailingPadding: CGFloat = 5.5
}

/// Who made the active speech model. Drives the logo in the pill's disc and
/// the colour the waveform picks up at its tips.
enum SpeechModelVendor: String, CaseIterable, Sendable {
    case nvidia
    case cohere
    case apple
    case qwen
    /// FluidAudio's own models (Bark).
    case fluid
    /// No model, or a maker with no mark here: a neutral glyph.
    case unknown

    /// Same mapping as the Models screen (`WebUIBridge.modelMaker`), so the
    /// pill and Settings always show the same maker for a model.
    @MainActor
    static func resolve(modelID: String?) -> SpeechModelVendor {
        guard let modelID, !modelID.isEmpty else { return .unknown }
        return SpeechModelVendor(rawValue: WebUIBridge.modelMaker(forModelID: modelID)) ?? .unknown
    }

    var displayName: String? {
        switch self {
        case .nvidia: "NVIDIA"
        case .cohere: "Cohere"
        case .apple: "Apple"
        case .qwen: "Qwen"
        case .fluid: "FluidAudio"
        case .unknown: nil
        }
    }

    /// The maker's colour as 0x RRGGBB: the tint the tips of tall bars pick
    /// up. Taken from each mark (NVIDIA's green a step lighter so it reads on
    /// the dark glass, Cohere's coral dot, Qwen's violet, FluidAudio's sky).
    /// Apple has no colour of its own, and no model none: Resonant's orange.
    var accentHex: UInt32 {
        switch self {
        case .nvidia: 0x8FD400
        case .cohere: 0xFF7759
        case .qwen: 0x9A96FF
        case .fluid: 0x38BDF8
        case .apple, .unknown: Self.resonantOrangeHex
        }
    }

    static let resonantOrangeHex: UInt32 = 0xEE6A3A
    static let resonantOrange = color(resonantOrangeHex)

    /// The colour loud bars show at their tips.
    var accent: Color { Self.color(accentHex) }

    static func color(_ hex: UInt32) -> Color {
        Color(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }

    /// One-colour marks are drawn in this colour; nil keeps the mark's own colours.
    var logoFill: Color? {
        switch self {
        case .nvidia: Color(red: 0x76 / 255, green: 0xB9 / 255, blue: 0x00 / 255)
        case .qwen: Color(red: 0x8F / 255, green: 0x8B / 255, blue: 0xFF / 255)
        case .apple, .unknown: .white
        case .cohere, .fluid: nil
        }
    }

    /// How wide the mark's ink runs inside the 21 disc, at its widest.
    /// Wide, airy marks run larger and compact, solid ones smaller, so they
    /// carry the same weight.
    var logoSize: CGFloat {
        switch self {
        case .nvidia: 15
        case .qwen: 13
        case .fluid: 13
        case .unknown: 11
        case .cohere, .apple: 12
        }
    }

    /// The maker's mark as SVG in a 24 × 24 box, the same drawings as
    /// `WebUI/src/components/BrandLogos.tsx`. Apple's comes from SF Symbols.
    fileprivate var svgBody: String? {
        switch self {
        case .nvidia:
            #"<path d="M8.948 8.798v-1.43a6.7 6.7 0 0 1 .424-.018c3.922-.124 6.493 3.374 6.493 3.374s-2.774 3.851-5.75 3.851c-.398 0-.787-.062-1.158-.185v-4.346c1.528.185 1.837.857 2.747 2.385l2.04-1.714s-1.492-1.952-4-1.952a6.016 6.016 0 0 0-.796.035m0-4.735v2.138l.424-.027c5.45-.185 9.01 4.47 9.01 4.47s-4.08 4.964-8.33 4.964c-.37 0-.733-.035-1.095-.097v1.325c.3.035.61.062.91.062 3.957 0 6.82-2.023 9.593-4.408.459.371 2.34 1.263 2.73 1.652-2.633 2.208-8.772 3.984-12.253 3.984-.335 0-.653-.018-.971-.053v1.864H24V4.063zm0 10.326v1.131c-3.657-.654-4.673-4.46-4.673-4.46s1.758-1.944 4.673-2.262v1.237H8.94c-1.528-.186-2.73 1.245-2.73 1.245s.68 2.412 2.739 3.11M2.456 10.9s2.164-3.197 6.5-3.533V6.201C4.153 6.59 0 10.653 0 10.653s2.35 6.802 8.948 7.42v-1.237c-4.84-.6-6.492-5.936-6.492-5.936z"/>"#
        case .cohere:
            ##"<path d="M8.1 14.3c.7 0 2.1 0 4-.8 2.2-.9 6.6-2.6 9.8-4.3C24.1 8 25 5 22.8 2.5 21.6 1.1 19.8.8 17.5.8H8.4C4.6.8 1.6 3.9 1.6 7.6s2.9 6.7 6.5 6.7Z" fill="#39594D"/><path d="M9.6 18.9c0-1.8 1.1-3.4 2.8-4.1l3.4-1.4c3.5-1.4 7.3 1.1 7.3 4.9 0 2.9-2.4 5.3-5.3 5.3h-3.7c-2.5 0-4.5-2.1-4.5-4.7Z" fill="#D18EE2"/><circle cx="4.9" cy="19.2" r="3.9" fill="#FF7759"/>"##
        case .fluid:
            ##"<path d="M12 2.5c3.4 4 5.6 7.1 5.6 10a5.6 5.6 0 0 1-11.2 0c0-2.9 2.2-6 5.6-10Z" fill="#0EA5E9"/><path d="M2.5 15.5c1.6 0 1.6-2 3.2-2s1.6 2 3.2 2 1.6-2 3.1-2 1.6 2 3.2 2 1.6-2 3.2-2 1.6 2 3.1 2" fill="none" stroke="#FFFFFF" stroke-width="1.6" stroke-linecap="round"/>"##
        case .qwen:
            #"<path d="M23.919 14.545 20.817 9.17l1.47-2.544a.56.56 0 0 0 0-.566l-1.633-2.83a.57.57 0 0 0-.49-.283h-6.207L12.487.402a.57.57 0 0 0-.49-.284H8.732a.56.56 0 0 0-.49.284L5.139 5.775h-2.94a.56.56 0 0 0-.49.284L.077 8.887a.56.56 0 0 0 0 .567L3.18 14.83l-1.47 2.545a.56.56 0 0 0 0 .566l1.634 2.83a.57.57 0 0 0 .49.283h6.205l1.47 2.545a.57.57 0 0 0 .49.284h3.266a.57.57 0 0 0 .49-.284l3.104-5.375h2.94a.57.57 0 0 0 .49-.283l1.634-2.828a.55.55 0 0 0-.004-.568M8.733.686l1.634 2.828-1.634 2.828H21.8L20.164 9.17H7.425L5.63 6.06Zm1.306 19.801-6.205-.002 1.634-2.83h3.265L2.201 6.344h3.267q3.182 5.517 6.367 11.032zm10.124-5.66L18.53 12l-6.532 11.315-1.634-2.83c2.129-3.673 4.25-7.351 6.373-11.028h3.592l3.102 5.374z"/>"#
        case .apple, .unknown:
            nil
        }
    }

    /// FluidAudio's wave is white and runs past its drop, so on light glass
    /// its ends would be lost: there the wave is dark sky outside the drop
    /// and white inside it. Same geometry, so it sits in the same place.
    fileprivate var lightGlassSVGBody: String? {
        guard self == .fluid else { return nil }
        let drop = "M12 2.5c3.4 4 5.6 7.1 5.6 10a5.6 5.6 0 0 1-11.2 0c0-2.9 2.2-6 5.6-10Z"
        let wave = "M2.5 15.5c1.6 0 1.6-2 3.2-2s1.6 2 3.2 2 1.6-2 3.1-2 1.6 2 3.2 2 1.6-2 3.2-2 1.6 2 3.1 2"
        return ##"<defs><clipPath id="drop"><path d="\##(drop)"/></clipPath></defs><path d="\##(drop)" fill="#0EA5E9"/><path d="\##(wave)" fill="none" stroke="#075985" stroke-width="1.6" stroke-linecap="round"/><path d="\##(wave)" fill="none" stroke="#FFFFFF" stroke-width="1.6" stroke-linecap="round" clip-path="url(#drop)"/>"##
    }

    /// The mark with its ink measured, so the disc can centre it on what
    /// the eye reads as its middle. Every maker goes through the same path.
    /// `onLightGlass` asks for the drawing that reads on light glass, for
    /// the marks that have one.
    @MainActor
    func artwork(onLightGlass: Bool = false) -> GlassPillMarkArtwork? {
        let lightBody = onLightGlass ? lightGlassSVGBody : nil
        if lightBody != nil, let cached = Self.lightGlassArtworkCache[self] { return cached }
        if lightBody == nil, let cached = Self.artworkCache[self] { return cached }
        let image: NSImage?
        var isTemplate = logoFill != nil
        if let svgBody = lightBody ?? svgBody {
            let svg = #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">\#(svgBody)</svg>"#
            image = NSImage(data: Data(svg.utf8))
        } else {
            let symbol = self == .apple ? "apple.logo" : "waveform"
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 48, weight: .medium))
            isTemplate = true
        }
        guard let image, let artwork = GlassPillMarkArtwork(image: image, isTemplate: isTemplate) else { return nil }
        if lightBody != nil {
            Self.lightGlassArtworkCache[self] = artwork
        } else {
            Self.artworkCache[self] = artwork
        }
        return artwork
    }

    @MainActor private static var artworkCache: [SpeechModelVendor: GlassPillMarkArtwork] = [:]
    @MainActor private static var lightGlassArtworkCache: [SpeechModelVendor: GlassPillMarkArtwork] = [:]
}

// MARK: - Clear glass (beta)

/// What the pill's glass is made of.
enum GlassPillSurfaceStyle: String, CaseIterable, Sendable {
    /// Clear glass over our own warm ink: white marks, whatever is behind.
    case dark
    /// Clear glass with almost nothing over it. The ink follows the
    /// system's appearance: dark by day, white by night.
    case clear
}

/// Whether the pill is drawn on clear glass. Off unless one of these says
/// otherwise, nearest first: the `RESONANT_GLASS_CLEAR` environment
/// variable, the Settings toggle, a PostHog flag.
enum GlassPillFeatureFlag {
    static let defaultsKey = "glassPillClearGlass"
    static let envKey = "RESONANT_GLASS_CLEAR"
    static let postHogFlagKey = "glass_pill_clear_glass"

    /// - Parameters:
    ///   - localValue: The Settings toggle.
    ///   - hasExplicitLocalValue: The toggle has been used on this Mac, so
    ///     it decides both ways. Before that only a `true` counts.
    ///   - remoteFlag: The PostHog flag's value: a Bool, or a variant name.
    static func resolveSurfaceStyle(
        localValue: Bool,
        hasExplicitLocalValue: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        remoteFlag: Any? = nil
    ) -> GlassPillSurfaceStyle {
        if let forced = environmentOverride(in: environment) { return forced }
        if hasExplicitLocalValue { return localValue ? .clear : .dark }
        if localValue { return .clear }
        return remoteAsksForClear(remoteFlag) ? .clear : .dark
    }

    static func environmentOverride(in environment: [String: String]) -> GlassPillSurfaceStyle? {
        guard let raw = environment[envKey] else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes": return .clear
        case "0", "false", "no": return .dark
        default: return nil
        }
    }

    static func remoteAsksForClear(_ flag: Any?) -> Bool {
        if let variant = flag as? String {
            return ["clear", "true"].contains(variant.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        return flag as? Bool == true
    }

    /// The one variable this reads, kept from launch: the environment does
    /// not change while the app runs, and the pill asks on every redraw.
    private static let processEnvironment: [String: String] =
        ProcessInfo.processInfo.environment[envKey].map { [envKey: $0] } ?? [:]

    @MainActor
    static func surfaceStyle(settings: SettingsManager) -> GlassPillSurfaceStyle {
        let localValue = settings.glassPillClearGlass
        let hasExplicitLocalValue = settings.hasExplicitGlassPillClearGlassPreference
        // The remote flag is only asked when nothing nearer has decided.
        let decidedHere = environmentOverride(in: processEnvironment) != nil || hasExplicitLocalValue || localValue
        return resolveSurfaceStyle(
            localValue: localValue,
            hasExplicitLocalValue: hasExplicitLocalValue,
            environment: processEnvironment,
            remoteFlag: decidedHere ? nil : AnalyticsManager.shared.getFeatureFlag(postHogFlagKey)
        )
    }
}

/// Every colour the pill and its menus are drawn in, in one place. The
/// surface decides which: white ink on dark glass (the default, and exactly
/// what the pill has always used), or on clear glass ink that follows the
/// system's appearance.
struct GlassPillPalette: Equatable, Sendable {
    enum Kind: String, Sendable {
        case darkHud
        case clearLight
        case clearDark
    }

    let kind: Kind

    /// The ink at full strength. States dim it (`ink.opacity(…)`).
    let ink: Color
    /// A message, your words, a status.
    let primary: Color
    let rowTitle: Color
    let rowTitleSelected: Color
    /// A row's detail, a note under the rows.
    let detail: Color
    /// How to stop, shown where your words will be.
    let hint: Color
    let timer: Color
    let check: Color
    let micSelected: Color
    let micUnselected: Color
    /// A mode's symbol in the left disc.
    let symbol: Color
    let rowHover: Color

    /// The disc's well: its floor, the shadow under its top lip, and the
    /// light caught by its bottom rim.
    let wellFill: Color
    let wellShadow: Color
    let wellRim: Color

    /// A waveform bar, before the maker's colour at its tips.
    let bar: Color
    /// The waveform at rest is the ink at the view's own opacity times this.
    let restingBarStrength: Double

    /// A fallback mic, a hint in place of the waveform.
    let warning: Color
    /// The triangle of a problem.
    let hazard: Color

    let fixText: Color
    let fixFill: Color
    let fixFillHover: Color
    let fixBorder: Color

    let progressLabel: Color
    let progressTrack: Color
    let progressFill: Color

    func restingBar(opacity: Double) -> Color {
        ink.opacity(opacity * restingBarStrength)
    }

    /// The line under a problem's message, and its `×` at rest: a step
    /// stronger than `detail`, which stays as it is for the menus.
    var issueDetail: Color {
        switch kind {
        case .darkHud: .white.opacity(0.66)
        case .clearLight: Self.warmInk.opacity(0.68)
        case .clearDark: .white.opacity(0.70)
        }
    }

    /// A problem's main action: the ink inverted into a solid tile.
    var issueTileFill: Color {
        switch kind {
        case .darkHud, .clearDark: .white.opacity(0.92)
        case .clearLight: Self.warmInk.opacity(0.88)
        }
    }

    var issueTileFillHover: Color {
        switch kind {
        case .darkHud, .clearDark: .white
        case .clearLight: Self.warmInk.opacity(0.96)
        }
    }

    var issueTileText: Color {
        switch kind {
        case .darkHud, .clearDark: Self.warmInk
        case .clearLight: .white
        }
    }

    /// The warm near-black the pill's dark glass is made of, as ink.
    static let warmInk = SpeechModelVendor.color(0x141312)

    static func resolve(surfaceStyle: GlassPillSurfaceStyle, colorScheme: ColorScheme) -> GlassPillPalette {
        switch surfaceStyle {
        case .dark: .darkHud
        case .clear: colorScheme == .light ? .clearLight : .clearDark
        }
    }

    /// White on warm ink: the values the pill shipped with.
    static let darkHud = GlassPillPalette(
        kind: .darkHud,
        ink: .white,
        primary: .white.opacity(0.92),
        rowTitle: .white.opacity(0.8),
        rowTitleSelected: .white.opacity(0.96),
        detail: .white.opacity(0.5),
        hint: .white.opacity(0.62),
        timer: .white.opacity(0.60),
        check: .white.opacity(0.9),
        micSelected: .white.opacity(0.9),
        micUnselected: .white.opacity(0.55),
        symbol: .white.opacity(0.86),
        rowHover: .white.opacity(0.12),
        wellFill: .black.opacity(0.34),
        wellShadow: .black.opacity(0.6),
        wellRim: .white.opacity(0.2),
        bar: .white.opacity(0.94),
        restingBarStrength: 1,
        warning: Color(red: 1, green: 0xB2 / 255, blue: 0x3E / 255),
        hazard: SpeechModelVendor.resonantOrange,
        fixText: .white,
        fixFill: .white.opacity(0.13),
        fixFillHover: .white.opacity(0.2),
        fixBorder: .white.opacity(0.18),
        progressLabel: .white.opacity(0.6),
        progressTrack: .white.opacity(0.14),
        progressFill: .white.opacity(0.9)
    )

    /// Clear glass by day: warm ink, and colours deep enough to read on it.
    static let clearLight = GlassPillPalette(
        kind: .clearLight,
        ink: warmInk,
        primary: warmInk.opacity(0.92),
        rowTitle: warmInk.opacity(0.74),
        rowTitleSelected: warmInk.opacity(0.94),
        detail: warmInk.opacity(0.52),
        hint: warmInk.opacity(0.52),
        timer: warmInk.opacity(0.52),
        check: warmInk.opacity(0.88),
        micSelected: warmInk.opacity(0.88),
        micUnselected: warmInk.opacity(0.52),
        symbol: warmInk.opacity(0.86),
        rowHover: warmInk.opacity(0.075),
        wellFill: .black.opacity(0.055),
        wellShadow: .black.opacity(0.16),
        wellRim: .white.opacity(0.85),
        bar: warmInk.opacity(0.84),
        restingBarStrength: 0.28 / 0.34,
        warning: SpeechModelVendor.color(0xD97A00),
        hazard: SpeechModelVendor.color(0xD97A00),
        fixText: warmInk,
        fixFill: warmInk.opacity(0.09),
        fixFillHover: warmInk.opacity(0.15),
        fixBorder: warmInk.opacity(0.14),
        progressLabel: warmInk.opacity(0.62),
        progressTrack: warmInk.opacity(0.12),
        progressFill: warmInk.opacity(0.86)
    )

    /// Clear glass by night: white ink, a shallower well.
    static let clearDark = GlassPillPalette(
        kind: .clearDark,
        ink: .white,
        primary: .white.opacity(0.96),
        rowTitle: .white.opacity(0.8),
        rowTitleSelected: .white.opacity(0.96),
        detail: .white.opacity(0.55),
        hint: .white.opacity(0.55),
        timer: .white.opacity(0.55),
        check: .white.opacity(0.9),
        micSelected: .white.opacity(0.9),
        micUnselected: .white.opacity(0.55),
        symbol: .white.opacity(0.86),
        rowHover: .white.opacity(0.14),
        wellFill: .black.opacity(0.24),
        wellShadow: .black.opacity(0.45),
        wellRim: .white.opacity(0.28),
        bar: .white.opacity(0.94),
        restingBarStrength: 1,
        warning: Color(red: 1, green: 0xB2 / 255, blue: 0x3E / 255),
        hazard: SpeechModelVendor.resonantOrange,
        fixText: .white,
        fixFill: .white.opacity(0.16),
        fixFillHover: .white.opacity(0.24),
        fixBorder: .white.opacity(0.2),
        progressLabel: .white.opacity(0.6),
        progressTrack: .white.opacity(0.14),
        progressFill: .white.opacity(0.9)
    )
}

private struct GlassPillPaletteKey: EnvironmentKey {
    static let defaultValue = GlassPillPalette.darkHud
}

extension EnvironmentValues {
    /// The colours the Glass pill's parts draw in. Dark glass unless the
    /// pill says otherwise.
    var glassPillPalette: GlassPillPalette {
        get { self[GlassPillPaletteKey.self] }
        set { self[GlassPillPaletteKey.self] = newValue }
    }
}

extension SpeechModelVendor {
    /// The maker's colour deep enough to read on light glass.
    var lightGlassAccentHex: UInt32 {
        switch self {
        case .nvidia: 0x558A00
        case .cohere: 0xE05436
        case .qwen: 0x6258E0
        case .fluid: 0x0284C7
        case .apple, .unknown: 0xD95324
        }
    }

    /// The colour loud bars show at their tips, on this palette's glass.
    func accent(for palette: GlassPillPalette) -> Color {
        palette.kind == .clearLight ? Self.color(lightGlassAccentHex) : accent
    }

    /// What a one-colour mark is drawn in on this palette's glass; nil
    /// keeps the mark's own colours.
    func logoFill(for palette: GlassPillPalette) -> Color? {
        guard palette.kind == .clearLight else { return logoFill }
        switch self {
        case .nvidia, .qwen: return Self.color(lightGlassAccentHex)
        case .apple, .unknown: return palette.ink
        case .cohere, .fluid: return nil
        }
    }
}

/// A mark and where its ink is. A logo's box is rarely centred on its ink
/// (Apple's leaf, the FluidAudio wave, NVIDIA's eye to one side), so the
/// disc centres the ink itself: halfway between the middle of its bounds and
/// its centre of mass, which is where a mark looks centred in a circle.
struct GlassPillMarkArtwork {
    let image: NSImage
    let isTemplate: Bool
    /// The ink's bounds in the image, 0…1, origin top left.
    let inkBounds: CGRect
    /// The ink's centre of mass, 0…1, origin top left.
    let inkCentroid: CGPoint

    var opticalCentre: CGPoint {
        CGPoint(x: (inkBounds.midX + inkCentroid.x) / 2, y: (inkBounds.midY + inkCentroid.y) / 2)
    }

    init?(image: NSImage, isTemplate: Bool) {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let height = 96
        let width = max(1, Int((CGFloat(height) * image.size.width / image.size.height).rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32
        ), let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height), from: .zero, operation: .sourceOver, fraction: 1)
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.bitmapData else { return nil }

        var minX = width, minY = height, maxX = -1, maxY = -1
        var mass = 0.0, sumX = 0.0, sumY = 0.0
        for y in 0..<height {
            for x in 0..<width {
                let alpha = Double(data[(y * width + x) * 4 + 3])
                guard alpha > 12 else { continue }
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
                mass += alpha
                sumX += alpha * (Double(x) + 0.5)
                sumY += alpha * (Double(y) + 0.5)
            }
        }
        guard maxX >= minX, maxY >= minY, mass > 0 else { return nil }
        image.isTemplate = isTemplate
        self.image = image
        self.isTemplate = isTemplate
        inkBounds = CGRect(
            x: CGFloat(minX) / CGFloat(width),
            y: CGFloat(minY) / CGFloat(height),
            width: CGFloat(maxX - minX + 1) / CGFloat(width),
            height: CGFloat(maxY - minY + 1) / CGFloat(height)
        )
        inkCentroid = CGPoint(x: sumX / mass / Double(width), y: sumY / mass / Double(height))
    }

    /// How to draw the mark so its ink is `inkSize` across at its widest and
    /// its optical centre lands on the centre of the frame it is placed in.
    func placement(inkSize: CGFloat) -> (size: CGSize, offset: CGSize) {
        let aspect = image.size.width / image.size.height
        // Ink extents in units of the image's height.
        let inkWidth = inkBounds.width * aspect
        let inkHeight = inkBounds.height
        let imageHeight = inkSize / max(inkWidth, inkHeight)
        let size = CGSize(width: imageHeight * aspect, height: imageHeight)
        let centre = opticalCentre
        return (size, CGSize(width: (0.5 - centre.x) * size.width, height: (0.5 - centre.y) * size.height))
    }
}

// MARK: - Surface

/// The glass under the pill, and under the menu a hover grows out of it.
/// Liquid Glass on macOS 26; before that a dark HUD material with a lit rim.
struct GlassPillSurface: View {
    var cornerRadius: CGFloat = GlassPillMetrics.cornerRadius
    /// The menu on its way out of (or back into) the pill, if any.
    var blob: GlassPillBlob? = nil
    /// Dark glass unless the clear glass beta is on (`GlassPillFeatureFlag`).
    var style: GlassPillSurfaceStyle = .dark
    /// Padding margins around the pill/circle for the rising/hanging drop.
    var margins: GlassPillGooShape.Margins = .pill
    /// Whether the drop rises above or hangs below the surface.
    var edge: GlassPillGooShape.DropEdge = .above
    /// Subtle rim-light angular rotation toward the pointer (radians, clamped to ±20°).
    var pointerLightAngleBias: Double = 0

    @Environment(\.colorScheme) private var colorScheme

    static var usesSystemGlass: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    private static let ink = Color(red: 0.094, green: 0.086, blue: 0.078)

    var body: some View {
        let shape = GlassPillGooShape(cornerRadius: cornerRadius, blob: blob, margins: margins, edge: edge)
        Group {
            if style == .clear {
                clearGlass(shape)
            } else if #available(macOS 26.0, *) {
                // Clear glass over our own dimming layer. Regular glass flips to
                // a light surface over bright windows and a glass tint is too
                // weak to stop it, which loses the white ink.
                ZStack {
                    Color.clear.glassEffect(.clear, in: shape)
                    shape.fill(Self.ink.opacity(0.58))
                }
            } else {
                let (rimStart, rimEnd) = Self.biasedGradientPoints(
                    from: CGPoint(x: 0, y: 0),
                    to: CGPoint(x: 1, y: 1),
                    biasRadians: pointerLightAngleBias
                )
                ZStack {
                    DarkHudMaterialBackground()
                    Self.ink.opacity(0.46)
                    LinearGradient(
                        stops: [
                            .init(color: .white.opacity(0.15), location: 0),
                            .init(color: .white.opacity(0), location: 0.48),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .clipShape(shape)
                .overlay {
                    shape.stroke(
                        LinearGradient(
                            stops: [
                                .init(color: .white.opacity(0.8), location: 0),
                                .init(color: .white.opacity(0.14), location: 0.28),
                                .init(color: .white.opacity(0.03), location: 0.56),
                                .init(color: .white.opacity(0.36), location: 1),
                            ],
                            startPoint: rimStart,
                            endPoint: rimEnd
                        ),
                        lineWidth: 0.75
                    )
                }
            }
        }
        // Room for the menu, which grows out above (or below) and past the sides.
        .padding(.top, -margins.top)
        .padding(.bottom, -margins.bottom)
        .padding(.horizontal, -margins.side)
        .allowsHitTesting(false)
    }

    /// The glass with almost nothing over it: a veil thin enough to keep
    /// what is behind, and a lit rim so the pill, its neck and its drop
    /// keep one edge over any window.
    @ViewBuilder
    private func clearGlass(_ shape: GlassPillGooShape) -> some View {
        let light = colorScheme == .light
        if #available(macOS 26.0, *) {
            let recipe: GlassPillClearGlass = light ? .light : .dark
            ZStack {
                // Clear, not regular: regular glass is milkier, and picks
                // its own tone from what is behind it.
                Color.clear.glassEffect(.clear, in: shape)
                shape.fill(recipe.veil)
                rim(shape, recipe)
            }
        } else {
            let recipe: GlassPillClearGlass = light ? .legacyLight : .legacyDark
            ZStack {
                if light {
                    LightHudMaterialBackground()
                } else {
                    DarkHudMaterialBackground()
                }
                recipe.veil
            }
            .clipShape(shape)
            .overlay { rim(shape, recipe) }
        }
    }

    /// The rim's light runs corner to corner across the pill and its drop
    /// together, so the two are lit as one piece of glass at every frame.
    private func rim(_ shape: GlassPillGooShape, _ recipe: GlassPillClearGlass) -> some View {
        GeometryReader { proxy in
            let lit = Self.litBounds(in: proxy.size, blob: blob, margins: margins, edge: edge)
            let width = max(proxy.size.width, 1)
            let height = max(proxy.size.height, 1)
            let (startPoint, endPoint) = Self.biasedGradientPoints(
                from: CGPoint(x: lit.minX / width, y: lit.minY / height),
                to: CGPoint(x: lit.maxX / width, y: lit.maxY / height),
                biasRadians: pointerLightAngleBias
            )
            ZStack {
                if let edge = recipe.edge {
                    shape.stroke(edge, lineWidth: recipe.rimWidth + 0.5)
                }
                shape.stroke(
                    LinearGradient(
                        stops: recipe.rim,
                        startPoint: startPoint,
                        endPoint: endPoint
                    ),
                    lineWidth: recipe.rimWidth
                )
            }
        }
    }

    static func biasedGradientPoints(
        from p0: CGPoint,
        to p1: CGPoint,
        biasRadians: Double
    ) -> (UnitPoint, UnitPoint) {
        let maxBias = Double.pi / 9 // ±20°
        let clamped = min(max(biasRadians, -maxBias), maxBias)
        guard abs(clamped) > 0.0001 else {
            return (UnitPoint(x: p0.x, y: p0.y), UnitPoint(x: p1.x, y: p1.y))
        }
        let mid = CGPoint(x: (p0.x + p1.x) / 2, y: (p0.y + p1.y) / 2)
        let cosA = cos(clamped)
        let sinA = sin(clamped)
        func rot(_ p: CGPoint) -> UnitPoint {
            let dx = Double(p.x - mid.x)
            let dy = Double(p.y - mid.y)
            return UnitPoint(
                x: Double(mid.x) + dx * cosA - dy * sinA,
                y: Double(mid.y) + dx * sinA + dy * cosA
            )
        }
        return (rot(p0), rot(p1))
    }

    /// The pill and its drop in the surface's own frame, which is larger
    /// than the pill by the shape's margins.
    static func litBounds(
        in size: CGSize,
        blob: GlassPillBlob?,
        margins: GlassPillGooShape.Margins = .pill,
        edge: GlassPillGooShape.DropEdge = .above
    ) -> CGRect {
        let pill = CGRect(
            x: margins.side,
            y: margins.top,
            width: max(0, size.width - 2 * margins.side),
            height: max(0, size.height - margins.top - margins.bottom)
        )
        guard let blob, blob.rise > 0.001 || blob.spread > 0.001 else { return pill }
        let raw = blob.rect
        let oriented = edge == .below
            ? CGRect(x: raw.minX, y: pill.height - raw.maxY, width: raw.width, height: raw.height)
            : raw
        return pill.union(oriented.offsetBy(dx: pill.minX, dy: pill.minY))
    }
}

/// What lies over the system's glass when the pill is clear, per appearance.
///
/// The veils are the thinnest that keep the ink readable over the window
/// that suits it least, measured on filmed frames (macOS 26.3): by day,
/// dark ink over a near-black window is 5.3:1; by night, white ink over a
/// white page is 3.6:1 (dark glass manages 5.0:1 there). Over a window of
/// its own tone either is past 8:1. Thinner looks clearer and loses the
/// words over the wrong window.
struct GlassPillClearGlass: Equatable, Sendable {
    /// Our own layer over the glass: a white veil by day, some of the
    /// pill's ink by night.
    var veil: Color
    /// The lit rim, from the top leading corner round to the bottom
    /// trailing one: bright where the light lands, and again, softer,
    /// where it leaves.
    var rim: [Gradient.Stop]
    var rimWidth: CGFloat
    /// A hairline under the rim that keeps an edge over a white window.
    var edge: Color?

    private static let ink = Color(red: 0.094, green: 0.086, blue: 0.078)

    private static func rim(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> [Gradient.Stop] {
        [
            .init(color: .white.opacity(a), location: 0),
            .init(color: .white.opacity(b), location: 0.28),
            .init(color: .white.opacity(c), location: 0.56),
            .init(color: .white.opacity(d), location: 1),
        ]
    }

    static let light = GlassPillClearGlass(
        veil: .white.opacity(0.38),
        rim: rim(0.88, 0.18, 0.04, 0.52),
        rimWidth: 0.75,
        edge: .black.opacity(0.07)
    )

    static let dark = GlassPillClearGlass(
        veil: ink.opacity(0.40),
        rim: rim(0.46, 0.10, 0.02, 0.26),
        rimWidth: 0.65,
        edge: nil
    )

    /// macOS 14 and 15: a HUD material stands in for the glass.
    static let legacyLight = GlassPillClearGlass(
        veil: .white.opacity(0.42),
        rim: rim(0.88, 0.18, 0.04, 0.52),
        rimWidth: 0.75,
        edge: .black.opacity(0.08)
    )

    static let legacyDark = GlassPillClearGlass(
        veil: ink.opacity(0.22),
        rim: rim(0.8, 0.14, 0.03, 0.36),
        rimWidth: 0.75,
        edge: nil
    )
}

/// The light counterpart of `DarkHudMaterialBackground`, under the clear
/// pill on macOS 14 and 15 when the system is in its light appearance.
struct LightHudMaterialBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: .aqua)
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Where a hover menu sits relative to the pill, in the pill's own
/// coordinates (origin at its top left, so the menu has a negative y).
struct GlassPillMenuGeometry: Equatable, Sendable {
    /// From the pill's series: 34 · 21 · 13 · 8 · 5. The menu floats 13
    /// above the pill and the two are fused along the width they share,
    /// with a waist at each end that eases out of both (see
    /// `GlassPillGooShape.neck`).
    static let gap: CGFloat = 13
    static let cornerRadius: CGFloat = 13
    static let padding: CGFloat = 5
    static let rowHeight: CGFloat = 26
    /// The listening pill's 144 times the golden ratio.
    static let width: CGFloat = 233
    static let maxRows = 5
    /// The menu reaches past the pill's ends, far enough for the neck's
    /// shoulder to clear the menu's own corner. Rows are inset to match, so
    /// a row's icon lands exactly above the disc (or the mic) it grew from.
    static let overhang = GlassPillMetrics.glyph
    static let rowInset = GlassPillMetrics.inset + overhang - padding

    let zone: GlassPillZone
    let pillSize: CGSize
    let menuSize: CGSize
    /// A problem's drop and the live words bubble sit centred over the pill,
    /// balanced even when a timer or control widens one side. Menus stay over
    /// their own disc unless `menuCentred` overrides the target horizontally.
    var centred = false
    /// Distance from the pill's right edge to the `.mic` slot when another
    /// trailing control (such as the meeting stop button) sits to its right.
    var trailingOffset: CGFloat = 0
    /// Optional horizontal overhang caps (in pill-local coordinates) so a
    /// dragged pill near a screen edge keeps its menus inside the display.
    var availableLeftOverhang: CGFloat? = nil
    var availableRightOverhang: CGFloat? = nil
    /// Centers only the expanded menu horizontally over the pill while keeping
    /// `anchor` on the hovered zone (for example, `.meetingQuickBar` rising
    /// from the recording disc).
    var menuCentred = false

    /// The part of the pill the menu grows from.
    var anchor: CGRect {
        let disc = GlassPillMetrics.disc
        let inset = GlassPillMetrics.inset
        let y = (pillSize.height - disc) / 2
        // A centred drop (or the live words bubble) rises out of the pill's
        // middle, so it is balanced at every frame and not only when the pill
        // is at its unlocked rest width.
        if centred || zone == .waveform {
            let x = inset + disc + GlassPillMetrics.gap
            let width = max(disc, min(GlassPillMetrics.waveformWidth, pillSize.width - 2 * x))
            return CGRect(x: (pillSize.width - width) / 2, y: y, width: width, height: disc)
        }
        switch zone {
        case .model:
            return CGRect(x: inset, y: y, width: disc, height: disc)
        case .mic:
            return CGRect(x: pillSize.width - inset - disc - trailingOffset, y: y, width: disc, height: disc)
        case .waveform:
            let x = inset + disc + GlassPillMetrics.gap
            let width = max(disc, min(GlassPillMetrics.waveformWidth, pillSize.width - 2 * x))
            return CGRect(x: (pillSize.width - width) / 2, y: y, width: width, height: disc)
        }
    }

    var menuRect: CGRect {
        let isMenuCentred = centred || menuCentred
        var x: CGFloat = if isMenuCentred {
            (pillSize.width - menuSize.width) / 2
        } else {
            switch zone {
            case .model: -Self.overhang
            case .mic: pillSize.width - trailingOffset + Self.overhang - menuSize.width
            case .waveform: (pillSize.width - menuSize.width) / 2
            }
        }
        if let left = availableLeftOverhang, let right = availableRightOverhang {
            let minX = -max(0, left)
            let maxX = pillSize.width + max(0, right) - menuSize.width
            if minX <= maxX {
                x = min(max(x, minX), maxX)
            } else {
                x = (minX + maxX) / 2
            }
        }
        return CGRect(x: x, y: -(Self.gap + menuSize.height), width: menuSize.width, height: menuSize.height)
    }

    static func menuHeight(rows: Int, extra: CGFloat = 0) -> CGFloat {
        CGFloat(max(1, min(rows, maxRows))) * rowHeight + 2 * padding + extra
    }
}

/// Where a menu grows from and where it comes to rest, in the pill's own
/// coordinates.
struct GlassPillMenuPlacement: Equatable, Sendable {
    var anchor: CGRect
    var target: CGRect

    init(anchor: CGRect, target: CGRect) {
        self.anchor = anchor
        self.target = target
    }

    init(_ geometry: GlassPillMenuGeometry) {
        self.init(anchor: geometry.anchor, target: geometry.menuRect)
    }

    func mixed(with other: GlassPillMenuPlacement, _ t: CGFloat) -> GlassPillMenuPlacement {
        func mix(_ a: CGRect, _ b: CGRect) -> CGRect {
            CGRect(
                x: a.minX + (b.minX - a.minX) * t,
                y: a.minY + (b.minY - a.minY) * t,
                width: a.width + (b.width - a.width) * t,
                height: a.height + (b.height - a.height) * t
            )
        }
        return GlassPillMenuPlacement(anchor: mix(anchor, other.anchor), target: mix(target, other.target))
    }
}

/// One frame of the menu as a drop of the pill's glass: where it is, how
/// far it has spread, and how hard it is being pulled.
struct GlassPillBlob: Equatable, Sendable {
    var placement: GlassPillMenuPlacement
    /// 0 inside the pill, 1 at rest above it. Overshoots, then settles.
    var rise: CGFloat
    /// 0 the size of the part it grew from, 1 the size of the menu.
    var spread: CGFloat
    /// How fast it is travelling, -1…1 (up is positive). A fast drop runs
    /// long and thin and its neck stretches.
    var stretch: CGFloat = 0
    /// The drop is only changing width under the same contents (the words
    /// bubble growing as you speak): the contents stay at full size.
    var steady = false

    static func settled(_ placement: GlassPillMenuPlacement, progress: CGFloat = 1) -> GlassPillBlob {
        GlassPillBlob(placement: placement, rise: progress, spread: min(max(progress, 0), 1))
    }

    fileprivate static func mix(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
    fileprivate static func smooth(_ t: CGFloat) -> CGFloat {
        let t = min(max(t, 0), 1)
        return t * t * (3 - 2 * t)
    }

    private var spreadClamped: CGFloat { min(max(spread, 0), 1) }

    /// The drop gains its height ahead of its width (it rises, then
    /// spreads), so the row furthest from the pill is not left waiting for
    /// the last of the spread.
    static let heightLead: CGFloat = 1.6
    private var tall: CGFloat { 1 - pow(1 - spreadClamped, Self.heightLead) }

    /// The drop's body in pill coordinates. It hangs from its bottom edge:
    /// upward speed pulls it long and thin, downward pull narrows it into the
    /// pill without kicking the top edge up, and landing past rest squashes it.
    var rect: CGRect {
        let anchor = placement.anchor
        let target = placement.target
        let upPull = max(stretch, 0)
        let downPull = max(-stretch, 0)
        let over = max(0, min(rise - 1, 0.25))
        let width = Self.mix(anchor.width, target.width, spread) * (1 - 0.15 * upPull - 0.12 * downPull) * (1 + 0.22 * over)
        let height = Self.mix(anchor.height, target.height, tall) * (1 + 0.16 * upPull - 0.04 * downPull) * (1 - 0.14 * over)
        let midX = Self.mix(anchor.midX, target.midX, spreadClamped)
        let bottom = Self.mix(anchor.maxY, target.maxY, rise)
        return CGRect(x: midX - width / 2, y: bottom - height, width: max(width, 1), height: max(height, 1))
    }

    /// The roundest the drop's corners get on the way: the disc's own size,
    /// one step up the series from the menu's 13.
    static let domeRadius = GlassPillMetrics.disc
    /// The spread over which the corners tighten from the dome's to the menu's.
    static let cornerEase: ClosedRange<CGFloat> = 0.15...0.8

    var cornerRadius: CGFloat {
        // A ball while it is the size of the disc it left, like a drop held
        // by its own surface. As it grows its corners stay close to the
        // radius it will rest at, so it reads as one object getting larger
        // and never balloons.
        let rect = rect
        let ball = min(rect.height, rect.width) / 2
        let t = Self.smooth((spreadClamped - Self.cornerEase.lowerBound) / (Self.cornerEase.upperBound - Self.cornerEase.lowerBound))
        return min(ball, Self.mix(Self.domeRadius, GlassPillMenuGeometry.cornerRadius, t))
    }

    /// True once the drop has come to rest as the menu (to within a hair).
    var isAtRest: Bool {
        spread >= 0.997 && abs(rise - 1) < 0.003 && abs(stretch) < 0.003
    }

    /// How the menu's contents ride this frame of the drop.
    var reveal: GlassPillMenuReveal {
        reveal(edge: .above)
    }

    func reveal(edge: GlassPillGooShape.DropEdge) -> GlassPillMenuReveal {
        let target = placement.target
        let rect = rect
        return GlassPillMenuReveal(
            spread: spreadClamped,
            carrying: !isAtRest,
            rise: rise,
            scale: GlassPillMenuHost<EmptyView>.contentScale(rect: rect, target: target),
            drop: GlassPillMenuHost<EmptyView>.window(rect: rect, target: target, edge: edge),
            size: target.size,
            source: CGPoint(x: placement.anchor.midX - target.minX, y: placement.anchor.height / 2),
            corner: min(cornerRadius, rect.width / 2, rect.height / 2),
            edge: edge
        )
    }
}

/// The menu's contents arrive with the drop, not after it, and nothing is
/// ever cut by its edge. The icon of the row in use (the model's logo, the
/// mic) is the part you touched: it leaves the pill inside the drop and
/// travels straight up to its row, the only copy of itself on screen while
/// it is in flight. Each row comes into focus once the drop is tall enough
/// to hold it, nearest the pill first, and its name is uncovered from the
/// icon outward by a soft edge that runs ahead of the drop's own.
struct GlassPillMenuReveal: Equatable, Sendable {
    /// 0 the size of the part it grew from, 1 the menu.
    var spread: CGFloat
    /// The active row's icon is drawn on its own, unscaled, travelling from
    /// the pill to its row. Off at rest, where the row draws its own icon.
    var carrying: Bool
    /// 0 inside the pill, 1 at rest above it.
    var rise: CGFloat = 1
    /// The one uniform scale the rows are drawn at this frame.
    var scale: CGFloat = 1
    /// The drop's body in the menu's own coordinates.
    var drop: CGRect = .zero
    /// The menu at rest.
    var size: CGSize = .zero
    /// The middle of the part of the pill the drop grew from: across in the
    /// menu's own coordinates, and how far below the drop's top edge it
    /// sits while the drop is still that part.
    var source: CGPoint = .zero
    /// The drop's corner radius this frame.
    var corner: CGFloat = 0
    /// The carried icon is the very glyph the pill shows (the maker's mark,
    /// the mic). Off when the pill shows something else there (the lock):
    /// then the pill keeps its glyph and the icon appears above it.
    var carriesSource = true
    /// Direction the drop grows from the pill/circle.
    var edge: GlassPillGooShape.DropEdge = .above

    static let rest = GlassPillMenuReveal(spread: 1, carrying: false)

    // MARK: Rows

    /// A row starts to show once the drop's top edge is this far above the
    /// row's middle (its glyphs are just inside), and is fully there
    /// `rowFade` further on, with air above them.
    static let rowClearance: CGFloat = 3
    static let rowFade: CGFloat = GlassPillMetrics.gap
    /// How far (in the menu's own points) a row rises into place.
    static let rowLift: CGFloat = 4
    /// How soft a row is before it is fully there (pt of blur).
    static let rowBlur: CGFloat = 3

    /// How much of a line whose middle is `centreY` down the menu is there.
    func opacity(centreY: CGFloat) -> CGFloat {
        let clear = edge == .below ? (drop.maxY - centreY) : (centreY - drop.minY)
        let t = min(max((clear - Self.rowClearance) / Self.rowFade, 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// `index` counts from the top of `count` rows. Rows ride the drop's
    /// bottom edge, so the one nearest the pill is inside it first.
    func rowOpacity(_ index: Int, of count: Int) -> CGFloat {
        if edge == .below {
            let centre = GlassPillMenuGeometry.padding + (CGFloat(index) + 0.5) * GlassPillMenuGeometry.rowHeight
            return opacity(centreY: centre)
        }
        let fromBottom = CGFloat(max(0, count - 1 - index))
        let centre = size.height - GlassPillMenuGeometry.padding - (fromBottom + 0.5) * GlassPillMenuGeometry.rowHeight
        return opacity(centreY: centre)
    }

    func rowOffset(_ index: Int, of count: Int) -> CGFloat {
        let lift = (1 - rowOpacity(index, of: count)) * Self.rowLift
        return edge == .below ? -lift : lift
    }

    func rowBlur(_ index: Int, of count: Int) -> CGFloat {
        let blur = (1 - rowOpacity(index, of: count)) * Self.rowBlur
        return blur < 0.01 ? 0 : blur
    }

    // MARK: Soft edge

    /// The widest the soft edge gets, and how far inside the drop's own
    /// edge it ends. Both shrink to nothing as that edge reaches its rest,
    /// so a menu at rest is not dimmed anywhere.
    static let feather: CGFloat = GlassPillMetrics.height
    static let featherInset: CGFloat = GlassPillMetrics.gap

    /// Where names are uncovered, across the menu: nothing outside
    /// `clear`, everything inside `full`. An edge that still has far to go
    /// (the one spreading away from the icons) wipes softly; the edge by
    /// the icons hardly moves, so they are sharp from the start.
    var wipe: (clear: ClosedRange<CGFloat>, full: ClosedRange<CGFloat>) {
        func edge(_ remaining: CGFloat) -> (inset: CGFloat, feather: CGFloat) {
            let remaining = max(0, remaining)
            return (min(Self.featherInset, remaining / 4), min(Self.feather, remaining / 2))
        }
        let left = edge(drop.minX)
        let right = edge(size.width - drop.maxX)
        let lo = drop.minX + left.inset
        let hi = max(lo, drop.maxX - right.inset)
        let mid = (lo + hi) / 2
        return (lo...hi, min(lo + left.feather, mid)...max(hi - right.feather, mid))
    }

    /// How much of a point `x` across the menu the soft edge lets through.
    func wipeOpacity(at x: CGFloat) -> CGFloat {
        let wipe = wipe
        if x < wipe.full.lowerBound {
            let span = wipe.full.lowerBound - wipe.clear.lowerBound
            return span > 0.001 ? min(max((x - wipe.clear.lowerBound) / span, 0), 1) : (x >= wipe.clear.lowerBound ? 1 : 0)
        }
        if x > wipe.full.upperBound {
            let span = wipe.clear.upperBound - wipe.full.upperBound
            return span > 0.001 ? min(max((wipe.clear.upperBound - x) / span, 0), 1) : (x <= wipe.clear.upperBound ? 1 : 0)
        }
        return 1
    }

    /// True while the soft edge is doing anything.
    var isWiping: Bool {
        drop.minX > 0.05 || size.width - drop.maxX > 0.05
    }

    // MARK: The carried icon

    /// The icon lands a moment before the drop finishes spreading, so it is
    /// already exactly in its row when the row takes it over.
    static let landing: CGFloat = 0.96
    var carriedProgress: CGFloat { min(max(spread / Self.landing, 0), 1) }

    /// Where the carried icon is seen, in the menu's own coordinates.
    /// Like the rows it rides the drop's bottom edge: it starts as far
    /// above that edge as the middle of the part it left, and climbs to
    /// its row as the drop spreads. Across, it goes from above that part
    /// to its row's slot, which is the same place, so it travels straight
    /// up. It never comes nearer the drop's top than the corner there is
    /// round, so it is inside the drop, clear of its edge, at every frame.
    func carriedPoint(row: CGPoint) -> CGPoint {
        let t = carriedProgress
        if edge == .below {
            let start = drop.minY + source.y
            let y = start + (row.y - start) * t
            let bottom = drop.maxY - max(source.y, min(corner, drop.height / 2))
            return CGPoint(x: source.x + (row.x - source.x) * t, y: max(min(y, bottom), min(start, bottom)))
        }
        let start = drop.maxY - source.y
        let y = start + (row.y - start) * t
        let top = drop.minY + max(source.y, min(corner, drop.height / 2))
        return CGPoint(x: source.x + (row.x - source.x) * t, y: min(max(y, top), max(start, top)))
    }

    /// Where to draw it so it is seen there: the rows' uniform scale is
    /// anchored on the drop's near-circle centre, and the icon is drawn inside
    /// them.
    func carriedCentre(row: CGPoint) -> CGPoint {
        let seen = carriedPoint(row: row)
        let k = max(scale, 0.01)
        let anchorY = edge == .below ? drop.minY : drop.maxY
        return CGPoint(
            x: drop.midX + (seen.x - drop.midX) / k,
            y: anchorY + (seen.y - anchorY) / k
        )
    }

    /// A row between the pill and the carried icon's own row has that icon
    /// pass through its icon slot. Its own icon waits until the carried
    /// one is a slot's height clear of it, so two never overlap.
    func iconOpacity(row index: Int, active: Int?) -> CGFloat {
        guard carrying, let active else { return 1 }
        if index == active { return 0 }
        func centre(_ row: Int) -> CGFloat {
            GlassPillMenuGeometry.padding + (CGFloat(row) + 0.5) * GlassPillMenuGeometry.rowHeight
        }
        if edge == .below {
            guard index < active else { return 1 }
            let carried = carriedPoint(row: CGPoint(x: source.x, y: centre(active))).y
            return Self.smooth((carried - centre(index) - GlassPillMetrics.glyph) / GlassPillMetrics.gap)
        }
        guard index > active else { return 1 }
        let carried = carriedPoint(row: CGPoint(x: source.x, y: centre(active))).y
        return Self.smooth((centre(index) - carried - GlassPillMetrics.glyph) / GlassPillMetrics.gap)
    }

    /// The carried icon grows from the pill's glyph size to the row's.
    func carriedScale(from start: CGFloat) -> CGFloat {
        start + (1 - start) * carriedProgress
    }

    /// The rise over which the pill's own glyph hands over to the carried
    /// one (and takes it back): they are the same drawing in the same
    /// place, so one dissolves into the other without a second image.
    static let handover: CGFloat = 0.06
    /// The part of the flight over which the pill's glyph is back.
    static let refill: ClosedRange<CGFloat> = 0.7...1

    private static func smooth(_ t: CGFloat) -> CGFloat {
        let t = min(max(t, 0), 1)
        return t * t * (3 - 2 * t)
    }

    var carriedOpacity: CGFloat {
        guard carrying else { return 0 }
        // A glyph the pill does not show appears once it is clear of the
        // one the pill does.
        return carriesSource ? Self.smooth(rise / Self.handover) : Self.smooth((rise - 0.12) / 0.2)
    }

    /// How much of the pill's own glyph shows: all of it at rest, none
    /// while its copy is in flight.
    var sourceOpacity: CGFloat {
        guard carrying, carriesSource else { return 1 }
        let home = 1 - Self.smooth(rise / Self.handover)
        let back = Self.smooth((carriedProgress - Self.refill.lowerBound) / (Self.refill.upperBound - Self.refill.lowerBound))
        return max(home, back)
    }
}

private struct GlassPillMenuRevealKey: EnvironmentKey {
    static let defaultValue = GlassPillMenuReveal.rest
}

extension EnvironmentValues {
    var glassPillMenuReveal: GlassPillMenuReveal {
        get { self[GlassPillMenuRevealKey.self] }
        set { self[GlassPillMenuRevealKey.self] = newValue }
    }
}

/// The pill and its menu as one outline. The menu starts as the hovered
/// part of the pill, swells out of its top, stretches a neck as it rises,
/// then settles fused to the pill with a waist, like two drops that have
/// run together. See `GlassPillLiquid` for how the surface is found.
struct GlassPillGooShape: Shape {
    struct Margins: Equatable, Sendable {
        var top: CGFloat
        var side: CGFloat
        var bottom: CGFloat

        static let pill = Margins(top: topMargin, side: sideMargin, bottom: 0)
        static let pillBelow = Margins(top: 0, side: sideMargin, bottom: topMargin)
        static let circle = Margins(top: 204, side: 272, bottom: 204)
    }

    enum DropEdge: String, Equatable, Sendable {
        case above
        case below
    }

    nonisolated static let topMargin: CGFloat = 164
    nonisolated static let sideMargin: CGFloat = 228

    var cornerRadius: CGFloat
    var blob: GlassPillBlob?
    var margins: Margins = .pill
    var edge: DropEdge = .above

    func path(in rect: CGRect) -> Path {
        let pill = CGRect(
            x: rect.minX + margins.side,
            y: rect.minY + margins.top,
            width: max(0, rect.width - 2 * margins.side),
            height: max(0, rect.height - margins.top - margins.bottom)
        )
        let base = Self.outline(pill: pill, cornerRadius: cornerRadius, blob: blob)
        guard edge == .below, let blob, pill.width > 0, blob.rise > 0.001 || blob.spread > 0.001 else {
            return base
        }
        let mirror = CGAffineTransform(translationX: 0, y: 2 * pill.midY).scaledBy(x: 1, y: -1)
        return base.applying(mirror)
    }

    /// The outline with the menu `progress` of the way out and at rest.
    static func outline(pill: CGRect, cornerRadius: CGFloat, menu: GlassPillMenuGeometry?, progress: CGFloat) -> Path {
        outline(
            pill: pill,
            cornerRadius: cornerRadius,
            blob: menu.map { GlassPillBlob.settled(GlassPillMenuPlacement($0), progress: progress) }
        )
    }

    static func outline(pill: CGRect, cornerRadius: CGFloat, blob: GlassPillBlob?) -> Path {
        let pillRadius = max(0, min(cornerRadius, pill.height / 2, pill.width / 2))
        guard let blob, pill.width > 0, blob.rise > 0.001 || blob.spread > 0.001 else {
            return Path(CGPath(roundedRect: pill, cornerWidth: pillRadius, cornerHeight: pillRadius, transform: nil))
        }
        // The surface and the glass's own fill ask for the same frame; static open/hover
        // frames also repeat across transitions. Keep a bounded 32-entry LRU cache.
        let key = Frame(size: pill.size, radius: pillRadius, blob: blob)
        let local = cache.withLock { state -> CGPath in
            if let hitIndex = state.entries.firstIndex(where: { $0.frame == key }) {
                let entry = state.entries[hitIndex]
                if hitIndex != state.entries.count - 1 {
                    state.entries.remove(at: hitIndex)
                    state.entries.append(entry)
                }
                return entry.path
            }
            let path = GlassPillLiquid(pillSize: pill.size, pillRadius: pillRadius, blob: blob)
                .outline(using: &state.scratch)
            if state.entries.count >= 32 {
                state.entries.removeFirst()
            }
            state.entries.append((key, path))
            return path
        }
        var shift = CGAffineTransform(translationX: pill.minX, y: pill.minY)
        return Path(local.copy(using: &shift) ?? local)
    }

    private struct Frame: Equatable {
        var size: CGSize
        var radius: CGFloat
        var blob: GlassPillBlob
    }

    private struct Cache {
        var entries: [(frame: Frame, path: CGPath)] = []
        var scratch = GlassPillLiquid.Scratch()
    }

    private static let cache = OSAllocatedUnfairLock<Cache>(uncheckedState: Cache())
}

/// The pill, the drop and the glass between them as one liquid surface.
///
/// Each part is a distance field (how far a point is from its edge), and
/// the three are joined with a smooth union: where two surfaces come
/// within `blend` of each other the glass between them fills in, by an
/// amount that grows as the cube of how close they are. So the meniscus
/// leaves each surface with no jump in direction or in curvature, the way
/// the menu's continuous corners leave its edges, at every frame: while
/// the drop swells out of the pill, while its neck stretches and spreads,
/// while it slides, and at rest. The outline is where the joined field is
/// zero, so there is one edge, and one surface for the glass to light.
///
/// Everything is in the pill's own coordinates (origin at its top left).
struct GlassPillLiquid {
    /// How near two surfaces have to be to pull together: the gap the menu
    /// rests at, so at rest the menu and the pill only meet through the neck.
    static let blend = GlassPillMenuGeometry.gap
    /// How far the neck's walls stand in from the ends of what the menu and
    /// the pill share, at rest. The meniscus eases out over this.
    static let lip = GlassPillMetrics.gap
    /// How much harder the glass pulls while the drop is still against
    /// the pill, as a share of `blend`.
    static let closePull: CGFloat = 0.5
    /// The outline is traced on a grid this fine (pt).
    static let grid: CGFloat = 1

    let pillSize: CGSize
    let pillRadius: CGFloat
    let body: CGRect
    let corner: GlassPillCorner
    /// The glass between the drop and the pill: its walls matter, its ends
    /// are buried in the two.
    let neck: CGRect?
    /// How hard the neck's left and right walls pull on the drop above them.
    let neckPull: (left: CGFloat, right: CGFloat)
    let blend: CGFloat

    init(pillSize: CGSize, pillRadius: CGFloat, blob: GlassPillBlob) {
        self.pillSize = pillSize
        self.pillRadius = pillRadius
        body = blob.rect
        let radius = blob.cornerRadius
        corner = GlassPillCorner(radius: radius, in: body.size)
        // How far the drop's underside is above the pill's top.
        let gap = -body.maxY
        let apart = GlassPillBlob.smooth(gap / Self.blend)
        // The part the drop starts as sits `inset` inside the pill. With
        // no more pull than that, a drop that has not moved leaves the pill
        // exactly a pill; the pull comes up as the drop does. While the two
        // are close the glass pulls harder (wider, rounder joins), and it
        // eases to `blend` as the drop reaches its rest.
        let flight = Self.blend * (1 + Self.closePull * (1 - apart))
        let k = GlassPillBlob.mix(GlassPillMetrics.inset, flight, GlassPillBlob.smooth(blob.rise / 0.3))
        blend = k

        // The neck runs from inside the drop to inside the pill, deep
        // enough at both ends that it changes nothing when it first forms.
        let up = min(k, body.height / 2)
        let top = body.maxY - up
        let bottom = pillSize.height / 2
        guard bottom - top > 0.01 else {
            neck = nil
            neckPull = (0, 0)
            return
        }
        // Two wet surfaces this close are joined everywhere they face each
        // other: the neck's walls stand where the space between the drop
        // and the pill opens to the gap they rest at (out on the pill's
        // cap, or under the drop's corner, while the two are nearer than
        // that), so the opening beside the neck is never a thin slit. As the drop
        // lifts away the walls come in to the ends of the flats, then a
        // further `lip`, which is where they rest.
        let near = max(Self.blend - max(gap, 0), 0)
        // How far in from where a round corner of radius `r` starts its
        // surface has lifted `near` away.
        func lifted(_ r: CGFloat) -> CGFloat {
            let n = min(near, r)
            return (r * r - (r - n) * (r - n)).squareRoot()
        }
        let r = min(radius, body.width / 2, body.height / 2)
        let flatLeft = max(body.minX + corner.reach - lifted(r), body.minX)
        let flatRight = min(body.maxX - corner.reach + lifted(r), body.maxX)
        let capLeft = pillRadius - lifted(pillRadius)
        let capRight = pillSize.width - pillRadius + lifted(pillRadius)
        var left = max(flatLeft, capLeft) + Self.lip * apart
        var right = min(flatRight, capRight) - Self.lip * apart
        let least = min(GlassPillMetrics.inset, body.width / 2)
        if right - left < 2 * least {
            let mid = min(max((left + right) / 2, body.minX + least), body.maxX - least)
            left = mid - least
            right = mid + least
        }
        neck = CGRect(x: left, y: top, width: right - left, height: bottom - top)
        // A wall standing right under the drop's own side is that side
        // carried on down; the meniscus under the drop grows as the wall
        // comes in from it.
        neckPull = (min(k, max(left - body.minX, 0)), min(k, max(body.maxX - right, 0)))
    }

    /// Two surfaces as one: the nearer of the two, pulled out where they
    /// are within `k` of each other. Cubic, so the pull starts with no
    /// curvature.
    static func union(_ a: CGFloat, _ b: CGFloat, _ k: CGFloat) -> CGFloat {
        let h = max(k - abs(a - b), 0) / k
        return min(a, b) - h * h * h * k / 6
    }

    /// How far below the pill's top edge the pull reaches (pt): to its
    /// middle. The drop comes out of the top, so the pill's tips and its
    /// underside stay exactly a pill, however near the drop is to them.
    static let reachDown = GlassPillMetrics.height / 2

    /// How far a point is from the joined surface: negative inside.
    func distance(x: CGFloat, y: CGFloat) -> CGFloat {
        // Above the pill and neck interaction band only the drop contributes.
        if y < -blend - 2 && (neck == nil || y < neck!.minY - blend - 2) {
            return corner.distance(from: CGPoint(x: x, y: y), to: body)
        }
        // The pill: a rounded rectangle with circular corners (a capsule).
        let px = abs(x - pillSize.width / 2) - (pillSize.width / 2 - pillRadius)
        let py = abs(y - pillSize.height / 2) - (pillSize.height / 2 - pillRadius)
        let pill = hypot(max(px, 0), max(py, 0)) + min(max(px, py), 0) - pillRadius
        // Below the pill's midline the pull has faded out completely.
        if y >= Self.reachDown {
            if y > body.maxY + 4 && pill < 4 { return pill }
            return min(pill, corner.distance(from: CGPoint(x: x, y: y), to: body))
        }
        let drop = corner.distance(from: CGPoint(x: x, y: y), to: body)
        // The pull fades out, smoothly, below the pill's top.
        let k = y <= 0 ? blend : blend * (1 - GlassPillBlob.smooth(y / Self.reachDown))
        guard k > 0.05 else {
            return min(pill, drop)
        }

        guard let neck else { return Self.union(pill, drop, k) }
        let nx = abs(x - neck.midX) - neck.width / 2
        let ny = abs(y - neck.midY) - neck.height / 2
        let wall = hypot(max(nx, 0), max(ny, 0)) + min(max(nx, ny), 0)
        let pull = x < neck.midX ? neckPull.left : neckPull.right
        let hung = pull > 0.05 ? Self.union(drop, wall, pull) : min(drop, wall)
        return Self.union(pill, hung, k)
    }

    struct Scratch {
        var field: [CGFloat] = []
        var next: [Int32] = []
        var loop: [CGPoint] = []
        var points: [CGPoint] = []
    }

    /// Where the field is zero, traced clockwise on screen.
    func outline() -> CGPath {
        var scratch = Scratch()
        return outline(using: &scratch)
    }

    /// Where the field is zero, traced clockwise on screen, reusing caller-owned buffers.
    func outline(using scratch: inout Scratch) -> CGPath {
        var field = scratch.field
        var next = scratch.next
        var loop = scratch.loop
        var points = scratch.points
        scratch.field = []
        scratch.next = []
        scratch.loop = []
        scratch.points = []
        defer {
            scratch.field = field
            scratch.next = next
            scratch.loop = loop
            scratch.points = points
        }

        let h = Self.grid
        // The field is only worked out near the surface: first on a grid
        // `coarse` times wider, then finely in the cells of that grid the
        // surface can pass through (the field changes by at most about a
        // point per point, so a cell whose corners are all far from zero
        // holds none of it).
        let coarse = 4
        let bounds = CGRect(origin: .zero, size: pillSize).union(body).insetBy(dx: -3, dy: -3)
        // Off the whole points the pill's edges lie on, so no grid point
        // sits exactly on the surface.
        let x0 = bounds.minX.rounded(.down) - 0.37
        let y0 = bounds.minY.rounded(.down) - 0.37
        let cellsX = Int(((bounds.maxX - x0) / (h * CGFloat(coarse))).rounded(.up))
        let cellsY = Int(((bounds.maxY - y0) / (h * CGFloat(coarse))).rounded(.up))
        let nx = cellsX * coarse, ny = cellsY * coarse
        let stride = nx + 1
        // Cell half-diagonal is 2*sqrt(2) ~= 2.83 pt; with smooth-union gradient <= 1.2, 4.6 pt is strictly safe.
        let far = h * CGFloat(coarse) * 1.15
        let fieldCount = stride * (ny + 1)
        let edgeCount = 2 * fieldCount
        if field.count < fieldCount {
            field = [CGFloat](repeating: .nan, count: fieldCount)
        } else {
            field.withUnsafeMutableBufferPointer { buffer in
                for index in 0..<fieldCount {
                    buffer[index] = .nan
                }
            }
        }
        // Every grid edge the surface crosses gets a point; each cell joins
        // its points so that the glass is on the right of the way round.
        // Edge ids: 2n for the edge running right from grid point n, 2n + 1
        // for the one running down.
        if next.count < edgeCount {
            next = [Int32](repeating: -1, count: edgeCount)
        } else {
            next.withUnsafeMutableBufferPointer { buffer in
                for index in 0..<edgeCount {
                    buffer[index] = -1
                }
            }
        }
        field.withUnsafeMutableBufferPointer { field in
            next.withUnsafeMutableBufferPointer { next in
                @inline(__always) func value(_ i: Int, _ j: Int) -> CGFloat {
                    let n = j * stride + i
                    let v = field[n]
                    if v.isNaN {
                        let d = distance(x: x0 + CGFloat(i) * h, y: y0 + CGFloat(j) * h)
                        field[n] = d
                        return d
                    }
                    return v
                }
                for cj in 0..<cellsY {
                    let j0 = cj * coarse
                    for ci in 0..<cellsX {
                        let i0 = ci * coarse
                        let c0 = value(i0, j0)
                        let c1 = value(i0 + coarse, j0)
                        let c2 = value(i0, j0 + coarse)
                        let c3 = value(i0 + coarse, j0 + coarse)
                        let allNeg = c0 < 0 && c1 < 0 && c2 < 0 && c3 < 0
                        let allPos = c0 > 0 && c1 > 0 && c2 > 0 && c3 > 0
                        if (allNeg || allPos) && min(min(abs(c0), abs(c1)), min(abs(c2), abs(c3))) > far {
                            continue
                        }
                        for j in j0..<j0 + coarse {
                            for i in i0..<i0 + coarse {
                                let n = j * stride + i
                                let v0 = value(i, j), v1 = value(i + 1, j), v2 = value(i + 1, j + 1), v3 = value(i, j + 1)
                                let mask = (v0 < 0 ? 1 : 0) | (v1 < 0 ? 2 : 0) | (v2 < 0 ? 4 : 0) | (v3 < 0 ? 8 : 0)
                                guard mask != 0, mask != 15 else { continue }
                                let top = 2 * n, left = 2 * n + 1
                                let right = 2 * (n + 1) + 1, bottom = 2 * (n + stride)
                                switch mask {
                                case 1: next[top] = Int32(left)
                                case 2: next[right] = Int32(top)
                                case 4: next[bottom] = Int32(right)
                                case 8: next[left] = Int32(bottom)
                                case 3: next[right] = Int32(left)
                                case 6: next[bottom] = Int32(top)
                                case 12: next[left] = Int32(right)
                                case 9: next[top] = Int32(bottom)
                                case 14: next[left] = Int32(top)
                                case 13: next[top] = Int32(right)
                                case 11: next[right] = Int32(bottom)
                                case 7: next[bottom] = Int32(left)
                                case 5:
                                    if v0 + v1 + v2 + v3 < 0 {
                                        next[top] = Int32(right)
                                        next[bottom] = Int32(left)
                                    } else {
                                        next[top] = Int32(left)
                                        next[bottom] = Int32(right)
                                    }
                                default: // 10
                                    if v0 + v1 + v2 + v3 < 0 {
                                        next[left] = Int32(top)
                                        next[right] = Int32(bottom)
                                    } else {
                                        next[right] = Int32(top)
                                        next[left] = Int32(bottom)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        func crossing(_ edge: Int) -> CGPoint {
            let n = edge / 2
            let i = n % stride, j = n / stride
            let a = field[n]
            if edge % 2 == 0 {
                let b = field[n + 1]
                return CGPoint(x: x0 + (CGFloat(i) + a / (a - b)) * h, y: y0 + CGFloat(j) * h)
            }
            let b = field[n + stride]
            return CGPoint(x: x0 + CGFloat(i) * h, y: y0 + (CGFloat(j) + a / (a - b)) * h)
        }

        let path = CGMutablePath()
        for start in 0..<edgeCount where next[start] >= 0 {
            loop.removeAll(keepingCapacity: true)
            var edge = start
            while next[edge] >= 0 {
                loop.append(crossing(edge))
                let following = Int(next[edge])
                next[edge] = -1
                edge = following
            }
            Self.add(loop, points: &points, to: path)
        }
        return path
    }

    /// Adds a closed run of points as one smooth curve: straight where the
    /// points are in line, and through the middle of each short chord
    /// elsewhere, so there is no corner at any of them.
    private static func add(_ loop: [CGPoint], points: inout [CGPoint], to path: CGMutablePath) {
        guard loop.count >= 3 else { return }
        // Points in line with their neighbours say nothing.
        points.removeAll(keepingCapacity: true)
        if points.capacity < loop.count {
            points.reserveCapacity(loop.count)
        }
        for (index, point) in loop.enumerated() {
            let before = points.last ?? loop[loop.count - 1]
            let after = loop[(index + 1) % loop.count]
            let ax = after.x - before.x, ay = after.y - before.y
            let length = hypot(ax, ay)
            let off = length > 1e-9 ? abs((point.x - before.x) * ay - (point.y - before.y) * ax) / length : 0
            if off > 0.002 { points.append(point) }
        }
        guard points.count >= 3 else { return }
        func middle(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
        path.move(to: middle(points[points.count - 1], points[0]))
        for index in points.indices {
            path.addQuadCurve(to: middle(points[index], points[(index + 1) % points.count]), control: points[index])
        }
        path.closeSubpath()
    }
}

/// Apple's continuous corner, drawn the way Figma's corner smoothing does:
/// each straight edge eases into a circular arc through a cubic, so the
/// curvature grows from zero instead of jumping. When the rect is too small
/// to fit the ease it shrinks to a plain circular corner, so a drop as
/// round as it can be is still a true capsule.
struct GlassPillCorner {
    /// iOS's own corners sit at about 0.6.
    static let smoothing: CGFloat = 0.6

    private struct Chord {
        let ax: CGFloat
        let ay: CGFloat
        let ex: CGFloat
        let ey: CGFloat
        let invLenSq: CGFloat
    }

    /// How far along each edge the corner starts (the radius plus its ease).
    let reach: CGFloat
    /// Three cubics in corner space, `u` along the edge toward the corner and
    /// `v` along the next edge away from it, from (0, 0) to (reach, reach).
    private let segments: [[CGPoint]]
    /// The corner as a run of short chords, for measuring distance to it.
    private let curve: [CGPoint]
    private let chords: [Chord]

    init(radius: CGFloat, in size: CGSize, smoothing: CGFloat = Self.smoothing) {
        let budget = max(0, min(size.width, size.height) / 2)
        let r = max(0, min(radius, budget))
        let p = min((1 + smoothing) * r, budget)
        let xi = r > 0 ? max(0, min(smoothing, p / r - 1)) : 0
        let arc = CGFloat.pi / 2 * (1 - xi)
        let arcSide = sin(arc / 2) * r * 2.squareRoot()
        let alpha = (CGFloat.pi / 2 - arc) / 2
        let beta = CGFloat.pi / 4 * xi
        let c = r * tan(alpha / 2) * cos(beta)
        let d = c * tan(beta)
        let b = max(0, (p - arcSide - c - d) / 3)
        let a = 2 * b
        let e1 = CGPoint(x: a + b + c, y: d)
        let e2 = CGPoint(x: e1.x + arcSide, y: e1.y + arcSide)
        let n = hypot(c, d)
        let t1 = n > 1e-6 ? CGVector(dx: c / n, dy: d / n) : CGVector(dx: 1, dy: 0)
        let t2 = n > 1e-6 ? CGVector(dx: d / n, dy: c / n) : CGVector(dx: 0, dy: 1)
        let k = 4 / 3 * tan(arc / 4) * r
        reach = p
        segments = [
            [.zero, CGPoint(x: a, y: 0), CGPoint(x: a + b, y: 0), e1],
            [e1, CGPoint(x: e1.x + t1.dx * k, y: e1.y + t1.dy * k), CGPoint(x: e2.x - t2.dx * k, y: e2.y - t2.dy * k), e2],
            [e2, CGPoint(x: e2.x + d, y: e2.y + c), CGPoint(x: e2.x + d, y: e2.y + b + c), CGPoint(x: p, y: p)],
        ]
        var curve: [CGPoint] = []
        curve.reserveCapacity(19)
        curve.append(.zero)
        for s in segments {
            for step in 1...6 {
                let t = CGFloat(step) / 6, m = 1 - t
                curve.append(CGPoint(
                    x: m * m * m * s[0].x + 3 * m * m * t * s[1].x + 3 * m * t * t * s[2].x + t * t * t * s[3].x,
                    y: m * m * m * s[0].y + 3 * m * m * t * s[1].y + 3 * m * t * t * s[2].y + t * t * t * s[3].y
                ))
            }
        }
        self.curve = curve
        var chords: [Chord] = []
        chords.reserveCapacity(18)
        for index in 1..<curve.count {
            let a = curve[index - 1], b = curve[index]
            let ex = b.x - a.x, ey = b.y - a.y
            let lenSq = ex * ex + ey * ey
            if lenSq > 1e-12 {
                chords.append(Chord(ax: a.x, ay: a.y, ex: ex, ey: ey, invLenSq: 1 / lenSq))
            }
        }
        self.chords = chords
    }

    func roundedRect(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        guard reach > 0.01 else {
            path.addRect(rect)
            return path
        }
        // Each corner: where it is, the edge running into it, the edge leaving it.
        let corners: [(CGPoint, CGVector, CGVector)] = [
            (CGPoint(x: rect.maxX, y: rect.minY), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: 1)),
            (CGPoint(x: rect.maxX, y: rect.maxY), CGVector(dx: 0, dy: 1), CGVector(dx: -1, dy: 0)),
            (CGPoint(x: rect.minX, y: rect.maxY), CGVector(dx: -1, dy: 0), CGVector(dx: 0, dy: -1)),
            (CGPoint(x: rect.minX, y: rect.minY), CGVector(dx: 0, dy: -1), CGVector(dx: 1, dy: 0)),
        ]
        path.move(to: CGPoint(x: rect.minX + reach, y: rect.minY))
        for (k, e1, e2) in corners {
            func at(_ q: CGPoint) -> CGPoint {
                CGPoint(x: k.x - e1.dx * (reach - q.x) + e2.dx * q.y, y: k.y - e1.dy * (reach - q.x) + e2.dy * q.y)
            }
            path.addLine(to: at(.zero))
            for s in segments {
                path.addCurve(to: at(s[3]), control1: at(s[1]), control2: at(s[2]))
            }
        }
        path.closeSubpath()
        return path
    }

    /// The point `u` along the edge into the corner (0 where the corner
    /// starts; less is still on the flat), with the direction of travel.
    func point(at u: CGFloat) -> (point: CGPoint, tangent: CGVector) {
        guard u > 0, reach > 0.01 else { return (CGPoint(x: u, y: 0), CGVector(dx: 1, dy: 0)) }
        let u = min(u, 0.9 * reach)
        let s = segments.first { $0[3].x >= u } ?? segments[2]
        func x(_ t: CGFloat) -> CGFloat {
            let m = 1 - t
            return m * m * m * s[0].x + 3 * m * m * t * s[1].x + 3 * m * t * t * s[2].x + t * t * t * s[3].x
        }
        var lo: CGFloat = 0, hi: CGFloat = 1
        for _ in 0..<22 {
            let mid = (lo + hi) / 2
            if x(mid) < u { lo = mid } else { hi = mid }
        }
        let t = (lo + hi) / 2, m = 1 - t
        let y = m * m * m * s[0].y + 3 * m * m * t * s[1].y + 3 * m * t * t * s[2].y + t * t * t * s[3].y
        var dx = 3 * (m * m * (s[1].x - s[0].x) + 2 * m * t * (s[2].x - s[1].x) + t * t * (s[3].x - s[2].x))
        var dy = 3 * (m * m * (s[1].y - s[0].y) + 2 * m * t * (s[2].y - s[1].y) + t * t * (s[3].y - s[2].y))
        let n = hypot(dx, dy)
        if n > 1e-9 { dx /= n; dy /= n } else { dx = 1; dy = 0 }
        return (CGPoint(x: u, y: y), CGVector(dx: dx, dy: dy))
    }

    /// How far `p` is from the edge of `rect` drawn with this corner:
    /// negative inside. Exact beside the straight edges; at a corner, the
    /// distance to the corner's own curve.
    func distance(from p: CGPoint, to rect: CGRect) -> CGFloat {
        let qx = abs(p.x - rect.midX), qy = abs(p.y - rect.midY)
        let dx = qx - rect.width / 2, dy = qy - rect.height / 2
        guard reach > 0.01 else {
            return dx > 0 && dy > 0 ? hypot(dx, dy) : max(dx, dy)
        }
        // Along the edge toward the corner, and in from that edge.
        let u = dx + reach, v = -dy
        guard u > 0, v < reach else { return max(dx, dy) }
        if dx > 8 && dy > 8 {
            return hypot(dx, dy)
        }
        var best = CGFloat.greatestFiniteMagnitude
        chords.withUnsafeBufferPointer { buf in
            for index in 0..<buf.count {
                let s = buf[index]
                let ux = u - s.ax, vy = v - s.ay
                var along = (ux * s.ex + vy * s.ey) * s.invLenSq
                if along < 0 { along = 0 } else if along > 1 { along = 1 }
                let fx = ux - s.ex * along, fy = vy - s.ey * along
                let d2 = fx * fx + fy * fy
                if d2 < best { best = d2 }
            }
        }
        // Inside is below the curve (further in from the edge than it is).
        var inside = false
        if u < reach {
            var lo = 0, hi = curve.count - 1
            while hi - lo > 1 {
                let mid = (lo + hi) >> 1
                if curve[mid].x <= u { lo = mid } else { hi = mid }
            }
            let a = curve[lo], b = curve[hi]
            let t = b.x - a.x > 1e-9 ? (u - a.x) / (b.x - a.x) : 1
            inside = v > a.y + (b.y - a.y) * t
        }
        return inside ? -best.squareRoot() : best.squareRoot()
    }
}

// MARK: - Model disc

/// The well on the left: the model maker's mark. While the model works it
/// gives way to the Resonant mark, whose rings turn (`GlassPillDiscMark`); a
/// command agent's symbol gets a turning ring instead. Hovering it grows the
/// model menu out of the pill.
struct GlassPillModelDisc: View {
    enum Mark: Equatable {
        case vendor(SpeechModelVendor)
        /// Something other than the speech model is working (a command agent).
        case symbol(String)
        /// Resonant's own `1 + 6` mark, while a memory whisper is out. It
        /// pulses once from `pulseStartsAt`, when the whisper is absorbed.
        case resonant(pulseStartsAt: Date?)
    }

    let mark: Mark
    var accent: Color = .white
    var isWorking = false
    /// Subtle turning ring while a freshly switched model warms up in memory.
    var isPreparingModel = false
    /// Subtle crimson indicator on the disc when dictation runs over an active meeting.
    var showsMeetingBadge = false
    /// What VoiceOver reads, e.g. "Parakeet v3 · NVIDIA".
    var label: String? = nil
    /// 0 while the model menu is carrying this mark to or from its row
    /// (`GlassPillMenuReveal.sourceOpacity`), so there is only ever one.
    var markOpacity: CGFloat = 1
    /// A fixed frame of the processing mark (snapshots).
    var processingFrame: GlassPillProcessingMark.Frame? = nil
    var onHover: ((Bool) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.glassPillPalette) private var palette

    private var showsRing: Bool {
        if case .symbol = mark { return isWorking }
        return isPreparingModel && !isWorking
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(palette.wellFill.shadow(.inner(color: palette.wellShadow, radius: 0.75, x: 0, y: 1)))
            Circle()
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0), palette.wellRim],
                        startPoint: .center,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.5
                )
            markView
                .opacity(markOpacity)
            if showsRing {
                workingRing
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .topTrailing) {
            if showsMeetingBadge {
                Circle()
                    .fill(GlassPillMeetingColors.crimson)
                    .frame(width: 5.5, height: 5.5)
                    .overlay(Circle().strokeBorder(palette.wellFill, lineWidth: 1))
                    .offset(x: 1, y: -1)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
        .animation(.easeOut(duration: 0.2), value: showsRing)
        .overlay {
            if let onHover {
                AlwaysActiveHoverOverlay { hovering, _ in onHover(hovering) }
            }
        }
        .accessibilityElement()
        .accessibilityLabel(label ?? "Speech model")
    }

    @ViewBuilder
    private var markView: some View {
        switch mark {
        case .vendor(let vendor):
            GlassPillDiscMark(vendor: vendor, isWorking: isWorking, fixedFrame: processingFrame)
        case .symbol(let name):
            Image(systemName: name)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(palette.symbol)
        case .resonant(let pulseStartsAt):
            GlassPillWhisperMark(pulseStartsAt: pulseStartsAt)
        }
    }

    @ViewBuilder
    private var workingRing: some View {
        if reduceMotion {
            Circle()
                .strokeBorder(accent.opacity(0.55), lineWidth: 1.25)
        } else {
            TimelineView(.animation(minimumInterval: SystemLoadMonitor.shared.level.animationInterval(1.0 / 30.0))) { context in
                let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.8) / 0.8
                Circle()
                    .trim(from: 0, to: 0.17)
                    .stroke(accent, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .padding(0.9)
                    .rotationEffect(.degrees(turn * 360))
            }
        }
    }
}

/// A maker's mark, drawn so its ink sits dead centre of whatever frame it
/// is given (the disc, or a menu row's icon slot).
struct GlassPillVendorMark: View {
    let vendor: SpeechModelVendor
    /// Scales the mark's optical size, e.g. for a smaller slot.
    var scale: CGFloat = 1

    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        if let artwork = vendor.artwork(onLightGlass: palette.kind == .clearLight) {
            let placement = artwork.placement(inkSize: vendor.logoSize * scale)
            Group {
                if artwork.isTemplate {
                    Image(nsImage: artwork.image)
                        .renderingMode(.template)
                        .resizable()
                        .interpolation(.high)
                        .foregroundStyle(vendor.logoFill(for: palette) ?? palette.ink)
                } else {
                    Image(nsImage: artwork.image)
                        .resizable()
                        .interpolation(.high)
                }
            }
            .frame(width: placement.size.width, height: placement.size.height)
            .offset(placement.offset)
            .accessibilityHidden(true)
        }
    }
}

// MARK: - Waveform

/// Bar heights for one frame. Kept apart from the view so the motion can be
/// tested without a display.
///
/// Speech is not one block going up and down: each bar answers the voice in
/// its own way (a fixed weight and a pace of its own, from its index, so the
/// same voice always draws the same shape), and loudness reaches the middle
/// first and travels out to the ends a frame per bar. Silence is a row of dots.
struct GlassPillWaveformModel {
    enum Mode: Equatable { case live, working }

    private(set) var heights = [CGFloat](repeating: GlassPillMetrics.barRest, count: GlassPillMetrics.barCount)
    private(set) var opacities = [Double](repeating: 1, count: GlassPillMetrics.barCount)
    private var lastTime: TimeInterval?
    /// Recent loudness, oldest first, so it can travel out from the middle.
    private var history: [(time: TimeInterval, level: Double)] = []

    /// How long loudness takes to travel one bar out from the middle: the
    /// outermost bars hear it about a tenth of a second later.
    static let travel: TimeInterval = 1.0 / 60

    /// 0…1, fixed per bar (a hash of its index), so neighbours differ.
    static func character(_ index: Int, salt: UInt32 = 0) -> Double {
        var h = UInt32(truncatingIfNeeded: index &+ 1) &* 2_654_435_761 ^ (salt &* 40_503)
        h ^= h >> 15
        h = h &* 2_246_822_519
        h ^= h >> 13
        return Double(h % 10_000) / 10_000
    }

    /// Where bar `index` wants to be for a voice level of 0…1 at `time`.
    /// The middle bars reach highest; each bar answers at its own strength
    /// and pace, so a steady voice still looks like speech. With `steady`
    /// (Reduce Motion) only loudness moves the bars, in one symmetric shape.
    static func liveTarget(index: Int, level: Double, time: TimeInterval, steady: Bool) -> CGFloat {
        let centre = Double(GlassPillMetrics.barCount - 1) / 2
        let i = Double(index)
        let bell = exp(-pow((i - centre) / 4.4, 2))
        let reach: Double
        if steady {
            reach = level * (0.25 + 0.75 * bell) * 0.875
        } else {
            let weight = character(index)
            let pace = 6 + 7 * character(index, salt: 1)
            let phase = 2 * .pi * character(index, salt: 2)
            let syllable = 0.5 + 0.5 * sin(time * pace + phase) * sin(time * (1.7 + 1.3 * weight) + i * 0.9)
            let texture = 0.12 + 0.88 * (0.45 * weight + 0.55 * syllable)
            reach = level * (0.3 + 0.7 * bell) * texture * 1.35
        }
        return GlassPillMetrics.barRest + (GlassPillMetrics.barMax - GlassPillMetrics.barRest) * CGFloat(min(max(reach, 0), 1))
    }

    /// The level bar `index` hears at `time`: the voice as it was a moment
    /// ago, further out from the middle.
    private func heard(index: Int, at time: TimeInterval) -> Double {
        let centre = (GlassPillMetrics.barCount - 1) / 2
        let when = time - Double(abs(index - centre)) * Self.travel
        return history.last(where: { $0.time <= when + 1e-9 })?.level ?? history.first?.level ?? 0
    }

    mutating func step(mode: Mode, level: Double, time: TimeInterval, steady: Bool) {
        let dt = min(max(time - (lastTime ?? time), 0), 0.05)
        lastTime = time
        history.append((time, level))
        let horizon = Double(GlassPillMetrics.barCount) * Self.travel
        if let drop = history.firstIndex(where: { $0.time >= time - horizon }), drop > 1 {
            history.removeFirst(drop - 1)
        }
        // Bars jump up with the voice and settle back slowly.
        let attack = CGFloat(1 - pow(1 - 0.5, dt * 60))
        let release = CGFloat(1 - pow(1 - 0.16, dt * 60))
        for index in 0..<GlassPillMetrics.barCount {
            var target = GlassPillMetrics.barRest
            var opacity = 1.0
            switch mode {
            case .live:
                let voice = steady ? level : heard(index: index, at: time)
                target = Self.liveTarget(index: index, level: voice, time: time, steady: steady)
            case .working:
                if steady {
                    opacity = 0.5
                } else {
                    let phase = (time * 1.5 + Double(index) * 0.13).truncatingRemainder(dividingBy: 1)
                    opacity = 0.22 + 0.78 * pow(1 - phase, 3)
                }
            }
            let current = heights[index]
            heights[index] = current + (target - current) * (target > current ? attack : release)
            opacities[index] = opacity
        }
    }

    /// How much of the maker's colour a bar of `height` shows at its tips:
    /// none until it is well past half height, a little at the very top.
    static let tintStart: CGFloat = 0.55
    static let tintMax: Double = 0.75
    /// The tint fades in over the last few points of each end.
    static let tintLength: CGFloat = GlassPillMenuGeometry.padding

    static func tint(height: CGFloat) -> Double {
        let reach = (height - GlassPillMetrics.barRest) / (GlassPillMetrics.barMax - GlassPillMetrics.barRest)
        let t = Double(min(max((reach - tintStart) / (1 - tintStart), 0), 1))
        return tintMax * t * t * (3 - 2 * t)
    }
}

/// Fifteen bars in the palette's ink. Only a tall bar picks up the model maker's colour,
/// and only in its last few points at each end.
struct GlassPillWaveform: View {
    let mode: GlassPillWaveformModel.Mode
    let accent: Color
    /// Voice level 0…1, read once per frame.
    var level: @MainActor () -> Double = { 0 }
    /// Optional combined sampler supplying both voice level and dynamic tip accent per frame.
    var levelAndAccent: (@MainActor () -> (Double, Color))? = nil
    /// Fixed bar heights (snapshots); nil follows the voice.
    var fixedHeights: [CGFloat]? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.glassPillPalette) private var palette
    @State private var box = ModelBox()

    private final class ModelBox {
        var model = GlassPillWaveformModel()
    }

    var body: some View {
        Group {
            if let fixedHeights {
                Self.bars(heights: fixedHeights, opacities: nil, accent: accent, ink: palette.bar)
            } else {
                let interval = SystemLoadMonitor.shared.level.animationInterval(mode == .working ? (1.0 / 24.0) : (1.0 / 30.0))
                TimelineView(.animation(minimumInterval: interval, paused: reduceMotion && mode == .working)) { context in
                    let (voice, resolvedAccent) = sampleInput()
                    let frame = advance(to: context.date.timeIntervalSinceReferenceDate, voice: voice)
                    Self.bars(heights: frame.heights, opacities: frame.opacities, accent: resolvedAccent, ink: palette.bar)
                }
            }
        }
        .frame(height: GlassPillMetrics.disc)
        .accessibilityHidden(true)
    }

    @MainActor
    private func sampleInput() -> (Double, Color) {
        if let levelAndAccent {
            let (rawLevel, dynamicAccent) = levelAndAccent()
            return (min(max(rawLevel, 0), 1), dynamicAccent)
        }
        return (min(max(level(), 0), 1), accent)
    }

    @MainActor
    private func advance(to time: TimeInterval, voice: Double) -> GlassPillWaveformModel {
        let clampedVoice = mode == .live ? voice : 0
        box.model.step(mode: mode, level: clampedVoice, time: time, steady: reduceMotion)
        return box.model
    }

    static func bars(
        heights: [CGFloat],
        opacities: [Double]?,
        accent: Color,
        ink: Color = GlassPillPalette.darkHud.bar
    ) -> some View {
        Canvas { graphics, size in
            let midY = size.height / 2
            for index in 0..<min(heights.count, GlassPillMetrics.barCount) {
                let height = heights[index]
                let x = GlassPillMetrics.barsInset
                    + CGFloat(index) * (GlassPillMetrics.barWidth + GlassPillMetrics.barGap)
                let rect = CGRect(x: x, y: midY - height / 2, width: GlassPillMetrics.barWidth, height: height)
                let bar = Path(roundedRect: rect, cornerRadius: GlassPillMetrics.barWidth / 2)
                var layer = graphics
                layer.opacity = opacities?[index] ?? 1
                layer.fill(bar, with: .color(ink))
                let tint = GlassPillWaveformModel.tint(height: height)
                guard tint > 0.005 else { continue }
                let tip = min(GlassPillWaveformModel.tintLength, height / 2) / height
                layer.fill(bar, with: .linearGradient(
                    Gradient(stops: [
                        .init(color: accent.opacity(tint), location: 0),
                        .init(color: accent.opacity(0), location: tip),
                        .init(color: accent.opacity(0), location: 1 - tip),
                        .init(color: accent.opacity(tint), location: 1),
                    ]),
                    startPoint: CGPoint(x: x, y: rect.minY),
                    endPoint: CGPoint(x: x, y: rect.maxY)
                ))
            }
        }
    }
}

// MARK: - State slot

/// The icon on the right: what the pill is doing, or what went wrong.
struct GlassPillStateSlot: View {
    enum Glyph: Equatable {
        case mic
        case lock
        case memo
        case command
        case check
        case warning

        var symbolName: String {
            switch self {
            case .mic: "mic"
            case .lock: "lock"
            case .memo: "note.text"
            case .command: originalModeTheme(for: "command")?.iconName ?? "command"
            case .check: "checkmark"
            case .warning: "exclamationmark.triangle.fill"
            }
        }
    }

    /// The warning colour on dark glass. On screen, use the palette's.
    static let amber = GlassPillPalette.darkHud.warning

    let glyph: Glyph
    var isWarning = false
    /// The room is loud (see `RecordingNoiseGlyph`).
    var isNoisy = false
    var opacity: Double = 0.8

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        RecordingNoiseGlyph(
            symbolName: glyph.symbolName,
            ink: isWarning || glyph == .warning ? palette.warning : palette.ink.opacity(opacity),
            tint: palette.warning,
            isNoisy: isNoisy && !isWarning
        )
        .font(.system(size: glyph == .command ? 10 : 12, weight: .medium))
        .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
        .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
        .animation(reduceMotion ? .easeOut(duration: 0.14) : .spring(response: 0.3, dampingFraction: 0.7), value: glyph)
    }
}

/// The state slot while recording. It brightens with your voice and turns
/// amber for a fallback mic, or from below in a loud room. Hovering it grows the mic menu out of the pill.
struct GlassPillRecordingSlot: View {
    let coordinator: NotchCoordinator
    let glyph: GlassPillStateSlot.Glyph
    var hasProblem = false
    /// 0 while the mic menu is carrying this glyph to or from its row.
    var glyphOpacity: CGFloat = 1
    var onHover: (Bool) -> Void = { _ in }
    var onOpenMenu: () -> Void = {}

    var body: some View {
        let info = coordinator.recordingMicInfo
        let level = Double(min(max(coordinator.audioLevel, 0), 1))
        let isSilent = coordinator.isAudioInputSilent
        let isWarning = hasProblem || (info.map(MicSwitcherPolicy.glyphIsWarning) ?? false)
        let isNoisy = coordinator.noiseWarning.isActive
        let label = info.map(MicSwitcherPolicy.accessibilityLabel) ?? "Recording"

        GlassPillStateSlot(
            glyph: glyph,
            isWarning: isWarning,
            isNoisy: isNoisy,
            opacity: isSilent ? 0.4 : 0.6 + 0.4 * level
        )
        .opacity(glyphOpacity)
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in onHover(hovering) }
        }
        .accessibilityElement()
        .accessibilityLabel(isNoisy ? "\(label). \(RecordingNoiseCopy.title)" : label)
        .accessibilityAction(named: "Change microphone", onOpenMenu)
    }
}

// MARK: - Hover menus

/// The three parts of the pill you can hover: who is transcribing, what
/// you've said, and which mic is listening.
enum GlassPillZone: String, Hashable, Sendable {
    case model
    case waveform
    case mic
}

/// Where the pointer is, in terms of the pill.
enum GlassPillPointerTarget: Equatable, Sendable {
    /// On a part that has a menu.
    case zone(GlassPillZone)
    /// On the pill between its parts, on the neck, or on the menu that is out.
    case inside
    case outside
}

/// The pill's hoverable parts and the menu that is out, all in one
/// coordinate space (the panel's canvas, origin top left). The pointer is
/// placed against this, so a menu's fate never depends on enter and exit
/// events arriving in the right order from separate views.
struct GlassPillPointerMap: Equatable, Sendable {
    var pill: CGRect = .zero
    var zones: [GlassPillZone: CGRect] = [:]
    /// Where the open menu rests, plus the neck below it. Empty while no
    /// menu is open. It is the rest rect from the first frame, so the path
    /// from a disc up to the rows is covered while the drop is still rising.
    var menu: CGRect = .zero

    var isEmpty: Bool { pill.isEmpty }

    func target(at point: CGPoint) -> GlassPillPointerTarget {
        if let zone = zones.first(where: { $0.value.contains(point) })?.key {
            return .zone(zone)
        }
        if pill.contains(point) || (!menu.isEmpty && menu.contains(point)) {
            return .inside
        }
        return .outside
    }

    mutating func merge(_ other: GlassPillPointerMap) {
        if !other.pill.isEmpty { pill = other.pill }
        if !other.menu.isEmpty { menu = other.menu }
        zones.merge(other.zones) { _, new in new }
    }

    func offsetBy(dx: CGFloat, dy: CGFloat) -> GlassPillPointerMap {
        GlassPillPointerMap(
            pill: pill.isEmpty ? .zero : pill.offsetBy(dx: dx, dy: dy),
            zones: zones.mapValues { $0.isEmpty ? .zero : $0.offsetBy(dx: dx, dy: dy) },
            menu: menu.isEmpty ? .zero : menu.offsetBy(dx: dx, dy: dy)
        )
    }
}

struct GlassPillPointerMapKey: PreferenceKey {
    static let defaultValue = GlassPillPointerMap()

    static func reduce(value: inout GlassPillPointerMap, nextValue: () -> GlassPillPointerMap) {
        value.merge(nextValue())
    }
}

extension View {
    /// Reports this view's frame as one of the pill's hoverable parts.
    func glassPillZone(_ zone: GlassPillZone, in space: String) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: GlassPillPointerMapKey.self,
                    value: GlassPillPointerMap(zones: [zone: proxy.frame(in: .named(space))])
                )
            }
        }
    }
}

/// A damped spring, stepped by hand so the outline can react to speed.
struct GlassPillSpring: Equatable, Sendable {
    var value: Double = 0
    var velocity: Double = 0

    mutating func step(toward target: Double, stiffness: Double, damping: Double, dt: Double) {
        // Small fixed steps keep a stiff spring stable at any frame rate.
        var remaining = max(0, dt)
        while remaining > 0 {
            let h = min(remaining, 1.0 / 240)
            velocity += (stiffness * (target - value) - damping * velocity) * h
            value += velocity * h
            remaining -= h
        }
    }

    func isSettled(at target: Double) -> Bool {
        abs(target - value) < 0.0015 && abs(velocity) < 0.02
    }

    /// A spring the way Apple describes one: how long it takes (`response`,
    /// the period it would swing at with no damping, in seconds) and how
    /// much it is damped (1 arrives without passing its target).
    struct Tuning: Equatable, Sendable {
        var response: Double
        var damping: Double

        var stiffness: Double { pow(2 * .pi / response, 2) }
        var friction: Double { 4 * .pi * damping / response }
    }

    mutating func step(toward target: Double, _ tuning: Tuning, dt: Double) {
        step(toward: target, stiffness: tuning.stiffness, damping: tuning.friction, dt: dt)
    }
}

/// The physics of a menu leaving and rejoining the pill. One family of
/// springs: each keeps its place and its speed when its target changes, so
/// a drop turned back half way out, or sent to another part of the pill
/// while it is still rising, carries on from where it is.
struct GlassPillMotion: Equatable, Sendable {
    var rise = GlassPillSpring()
    var spread = GlassPillSpring()
    /// 1 once the drop has finished sliding over from another part of the pill.
    var slide = GlassPillSpring(value: 1)
    /// Where the drop is sliding from, when the pointer moved to another part.
    var slideFrom: GlassPillMenuPlacement?
    /// How fast the drop was already sliding (pt a second, across) when it
    /// was sent somewhere new, until the new slide takes that speed over.
    var slideCarry: Double?
    /// Reduce Motion: how far the contents have dissolved in, 0…1.
    var fade: Double = 0
    /// The current slide only resizes the same menu (see `resize(from:)`):
    /// nothing dissolves and the contents keep their size.
    var resizing = false

    /// Out: elastic and fast, with a crisp catch at the top (~2 pt past
    /// its rest). The body spreads a beat behind and lands cleanly.
    static let openRise = GlassPillSpring.Tuning(response: 0.18, damping: 0.62)
    static let openSpread = GlassPillSpring.Tuning(response: 0.21, damping: 0.74)
    /// Back: it narrows first, then the pill snaps it back in. No bounce.
    static let closeRise = GlassPillSpring.Tuning(response: 0.17, damping: 0.96)
    static let closeSpread = GlassPillSpring.Tuning(response: 0.14, damping: 0.96)
    /// Across, to another part of the pill.
    static let slideAcross = GlassPillSpring.Tuning(response: 0.19, damping: 0.76)
    /// Reduce Motion: how long the contents take to dissolve in or out.
    static let calmFade = 0.12

    mutating func advance(open: Bool, dt: Double) {
        let target: Double = open ? 1 : 0
        rise.step(toward: target, open ? Self.openRise : Self.closeRise, dt: dt)
        spread.step(toward: target, open ? Self.openSpread : Self.closeSpread, dt: dt)
        slide.step(toward: 1, Self.slideAcross, dt: dt)
        if rise.isSettled(at: target) { rise = GlassPillSpring(value: target) }
        if spread.isSettled(at: target) { spread = GlassPillSpring(value: target) }
        if slide.isSettled(at: 1) {
            slide = GlassPillSpring(value: 1)
            slideFrom = nil
            slideCarry = nil
            resizing = false
        }
        fade = open ? 1 : 0
    }

    mutating func snap(open: Bool) {
        rise = GlassPillSpring(value: open ? 1 : 0)
        spread = rise
        slide = GlassPillSpring(value: 1)
        slideFrom = nil
        slideCarry = nil
        fade = open ? 1 : 0
    }

    /// Reduce Motion: nothing travels. The menu is there at once and its
    /// contents dissolve in; on the way back they dissolve out, then the
    /// menu is gone.
    mutating func calm(open: Bool, dt: Double) {
        fade = min(max(fade + (open ? dt : -dt) / Self.calmFade, 0), 1)
        rise = GlassPillSpring(value: open || fade > 0 ? 1 : 0)
        spread = rise
        slide = GlassPillSpring(value: 1)
        slideFrom = nil
        slideCarry = nil
    }

    func isSettled(open: Bool) -> Bool {
        let target: Double = open ? 1 : 0
        return rise.isSettled(at: target) && spread.isSettled(at: target) && slideFrom == nil
    }

    func placement(toward placement: GlassPillMenuPlacement) -> GlassPillMenuPlacement {
        guard let slideFrom else { return placement }
        return slideFrom.mixed(with: placement, CGFloat(slide.value))
    }

    /// The pointer went to another part of the pill while the drop was on
    /// its way to (or resting at) `old`: from here on it slides from where
    /// it is now, at the speed it already had.
    mutating func retarget(from old: GlassPillMenuPlacement) {
        let current = placement(toward: old)
        slideCarry = slideFrom.map { slide.velocity * Double(old.target.midX - $0.target.midX) } ?? 0
        slideFrom = current
        slide = GlassPillSpring(value: 0)
        resizing = false
    }

    /// The same menu changed size where it rests (the words bubble widening
    /// as you speak): the drop eases to the new size from where it is.
    mutating func resize(from old: GlassPillMenuPlacement) {
        retarget(from: old)
        resizing = true
    }

    /// Hands the speed the drop had to the new slide, once it is known
    /// where that slide ends.
    mutating func carrySlide(toward placement: GlassPillMenuPlacement) {
        guard let carry = slideCarry else { return }
        slideCarry = nil
        guard let slideFrom else { return }
        let span = Double(placement.target.midX - slideFrom.target.midX)
        slide.velocity = abs(span) > 1 ? min(max(carry / span, -40), 40) : 0
    }

    func blob(toward placement: GlassPillMenuPlacement) -> GlassPillBlob {
        GlassPillBlob(
            placement: self.placement(toward: placement),
            rise: CGFloat(rise.value),
            spread: CGFloat(min(max(spread.value, 0), 1)),
            stretch: CGFloat(min(max(rise.velocity * 0.055, -1), 1)),
            steady: resizing
        )
    }

    private static func smooth(_ t: Double) -> CGFloat {
        let t = min(max(t, 0), 1)
        return CGFloat(t * t * (3 - 2 * t))
    }

    /// While the drop slides over, the menu it is leaving dissolves out
    /// and the one it is going to dissolves in, a little after.
    var slideOpacity: CGFloat {
        guard slideFrom != nil, !resizing else { return 1 }
        return Self.smooth((slide.value - 0.25) / 0.45)
    }

    var outgoingOpacity: CGFloat {
        guard slideFrom != nil, !resizing else { return 0 }
        return 1 - Self.smooth(slide.value / 0.4)
    }

    /// Reduce Motion's dissolve.
    var fadeOpacity: CGFloat { Self.smooth(fade) }
}

/// Which menu is out, and its motion. Menus open at once; closing waits a
/// beat so the pointer can cross from the pill into the menu.
@MainActor
@Observable
final class GlassPillHoverModel {
    /// The menu being drawn. Stays set while it flows back into the pill.
    private(set) var zone: GlassPillZone? {
        didSet { if zone != .mic { micNoiseLatch = .unset } }
    }
    private(set) var isOpen = false
    /// True while the drop is actively opening, sliding, or closing; pauses idle TimelineViews at rest.
    private(set) var isAnimating = false

    /// The pointer is on the pill or on the menu that is out.
    private(set) var isHeld = false
    /// True when the current menu opened automatically (live words, noise notice, etc.).
    private(set) var isOpenedByResting = false
    /// The menu the pointer is holding out, if any.
    var heldZone: GlassPillZone? { isHeld ? zone : nil }
    /// The active zone when either hovered or explicitly opened (e.g. via VoiceOver).
    var interactiveZone: GlassPillZone? {
        if isHeld { return zone }
        return (isOpen && !isOpenedByResting) ? zone : nil
    }
    /// True while the open mic menu has reserved footer space for the noise warning.
    var micMenuReservesNoiseSpace: Bool {
        zone == .mic && micNoiseLatch == .noisy
    }

    private enum MicNoiseLatch {
        case unset
        case quiet
        case noisy
    }

    @ObservationIgnored private var micNoiseLatch: MicNoiseLatch = .unset
    @ObservationIgnored private var hovered: Set<String> = [] {
        didSet { if isHeld == hovered.isEmpty { isHeld.toggle() } }
    }
    @ObservationIgnored private var closeTask: Task<Void, Never>?
    @ObservationIgnored private var motion = GlassPillMotion()
    @ObservationIgnored private var lastFrameTime: TimeInterval?
    @ObservationIgnored private var transitionStartedAt: TimeInterval?
    @ObservationIgnored private var lastPlacement: GlassPillMenuPlacement?
    @ObservationIgnored private var forgetScheduled = false
    @ObservationIgnored private var pauseScheduled = false
    @ObservationIgnored var reduceMotion = false
    /// What the menu that is out holds, as last drawn (see `showing`).
    @ObservationIgnored private var lastContent: GlassPillMenuContent?
    /// What the menu the drop is sliding away from held, while it dissolves.
    @ObservationIgnored private(set) var outgoing: GlassPillMenuContent?
    /// Parts whose glyph in the pill is not the icon their menu carries
    /// (the lock where the mic usually is): the pill keeps that glyph.
    @ObservationIgnored var keepsOwnGlyph: Set<GlassPillZone> = []
    /// Where the parts and the open menu are (see `setPointerMap`).
    @ObservationIgnored private(set) var pointerMap = GlassPillPointerMap()
    /// The last place the panel's pointer tracking reported, if it has.
    @ObservationIgnored private var lastPointer: CGPoint?
    /// The part the pointer is on. A menu opens when the pointer arrives on
    /// a part, not for as long as it rests there.
    @ObservationIgnored private var pointerZone: GlassPillZone?
    /// The menu that stays out on its own while nothing is hovered (your
    /// words, streaming above the waveform as you speak). Hovering another
    /// part slides the drop over; leaving slides it back here.
    @ObservationIgnored private(set) var restingZone: GlassPillZone?
    /// Notified whenever the menu opens, closes, or switches zones so the owning
    /// controller can re-sync window click-through without waiting for pointer movement.
    @ObservationIgnored var onOpenStateChanged: (() -> Void)?

    static let closeGrace: Duration = .milliseconds(50)
    private static let pointerKey = "pointer"

    func hover(_ zone: GlassPillZone, _ hovering: Bool) {
        setHovered("zone:\(zone.rawValue)", hovering)
        if hovering { open(zone) }
    }

    /// The pointer is over the menu itself.
    func hoverMenu(_ hovering: Bool) {
        setHovered("menu", hovering)
    }

    /// The pointer's place on the panel's canvas, from whoever tracks it
    /// for the whole panel. `nil` when it is not over the panel at all.
    /// This is what keeps a menu open on the way from a disc, across the
    /// pill and the neck, into the rows.
    func pointerMoved(to point: CGPoint?) {
        lastPointer = point
        let target = point.map(pointerMap.target(at:)) ?? .outside
        let arrivedOn: GlassPillZone? = if case .zone(let zone) = target, zone != pointerZone { zone } else { nil }
        pointerZone = if case .zone(let zone) = target { zone } else { nil }
        apply(target, opening: arrivedOn)
    }

    /// The parts moved or a menu came out or went back: the pointer may now
    /// be over something else without having moved. Never opens a menu.
    func setPointerMap(_ map: GlassPillPointerMap) {
        guard map != pointerMap else { return }
        pointerMap = map
        guard let lastPointer, !map.isEmpty else { return }
        apply(map.target(at: lastPointer), opening: nil)
    }

    private func apply(_ target: GlassPillPointerTarget, opening: GlassPillZone?) {
        if let opening {
            setHovered(Self.pointerKey, true)
            open(opening)
            return
        }
        switch target {
        case .zone, .inside:
            // Only a menu that is out is held; resting on the pill opens nothing.
            guard isOpen else { return }
            setHovered(Self.pointerKey, true)
        case .outside:
            // The pointer is known to be off the pill and the menu: nothing
            // a single view said earlier can still be true.
            guard !hovered.isEmpty else { return }
            hovered.removeAll()
            scheduleClose()
        }
    }

    func open(_ newZone: GlassPillZone) {
        openZone(newZone, openedByResting: false)
    }

    private func openZone(_ newZone: GlassPillZone, openedByResting: Bool) {
        closeTask?.cancel()
        closeTask = nil
        let wasOpen = isOpen
        let sameZone = zone == newZone
        if !sameZone {
            if zone != nil, motion.rise.value > 0.02, let lastPlacement, !reduceMotion {
                // Another part of the pill while a menu is out, or on its
                // way out: the same drop slides across from wherever it
                // is, instead of a second one growing.
                motion.retarget(from: lastPlacement)
                outgoing = lastContent
            } else {
                motion = GlassPillMotion()
                lastFrameTime = nil
                outgoing = nil
            }
            lastContent = nil
            lastPlacement = nil
            zone = newZone
        }
        isOpen = true
        isOpenedByResting = openedByResting
        if !sameZone || !wasOpen {
            micNoiseLatch = .unset
            if lastFrameTime == nil {
                transitionStartedAt = Date.timeIntervalSinceReferenceDate
            }
            isAnimating = true
            onOpenStateChanged?()
        }
    }

    /// Sets (or clears, with `nil`) the menu that stays out by itself. A
    /// resting menu opens at once unless the pointer is holding another one
    /// out; clearing it sends it back in unless the pointer is on it.
    func setResting(_ newZone: GlassPillZone?) {
        let previous = restingZone
        restingZone = newZone
        guard hovered.isEmpty else { return }
        if let newZone {
            if isOpen, !isOpenedByResting, zone != newZone { return }
            if !isOpen || zone != newZone { openZone(newZone, openedByResting: true) }
        } else if let previous, isOpen, zone == previous {
            close()
        }
    }

    /// The menu that is out changed size where it rests: ease the drop to
    /// it instead of jumping. Contents stay put and do not dissolve.
    func resize() {
        guard isOpen, zone != nil, let lastPlacement, !reduceMotion else { return }
        motion.resize(from: lastPlacement)
        outgoing = nil
        if lastFrameTime == nil {
            transitionStartedAt = Date.timeIntervalSinceReferenceDate
        }
        isAnimating = true
    }

    func close(immediately: Bool = false) {
        closeTask?.cancel()
        closeTask = nil
        hovered.removeAll()
        guard zone != nil else { return }
        if !immediately, let restingZone {
            // A menu picked from goes back to the words, not into the pill.
            if zone != restingZone {
                openZone(restingZone, openedByResting: true)
            } else {
                isOpenedByResting = true
            }
            return
        }
        let wasOpen = isOpen
        isOpen = false
        isOpenedByResting = false
        if immediately {
            motion = GlassPillMotion()
            lastFrameTime = nil
            transitionStartedAt = nil
            lastPlacement = nil
            lastContent = nil
            outgoing = nil
            zone = nil
            isAnimating = false
        } else if wasOpen {
            if lastFrameTime == nil {
                transitionStartedAt = Date.timeIntervalSinceReferenceDate
            }
            isAnimating = true
        }
        if wasOpen {
            onOpenStateChanged?()
        }
    }

    /// The menu's contents as they are being drawn, so that if the drop is
    /// sent to another part they can dissolve out while it slides.
    func showing(_ content: GlassPillMenuContent) {
        lastContent = content
    }

    /// Latches the microphone menu's noise footer for the duration of one open
    /// session so rows never shift under the pointer when noise starts or clears.
    func micMenuShowsNoise(liveIsNoisy: Bool) -> Bool {
        guard zone == .mic else { return false }
        switch micNoiseLatch {
        case .unset:
            micNoiseLatch = liveIsNoisy ? .noisy : .quiet
            return liveIsNoisy
        case .quiet:
            return false
        case .noisy:
            return true
        }
    }

    /// True while a menu that came out by itself flows back with nobody
    /// pointing: it keeps what it said instead of changing on the way in.
    func isReturning(_ content: GlassPillMenuContent) -> Bool {
        !isHeld && lastContent == content
    }

    /// True when the icon the menu carries is the glyph the pill shows.
    func carriesSource(_ zone: GlassPillZone) -> Bool {
        !keepsOwnGlyph.contains(zone)
    }

    /// How much of a part's own glyph shows this frame: none while the
    /// menu that grew from it has that glyph in flight.
    func sourceOpacity(for part: GlassPillZone) -> CGFloat {
        guard part == zone, let lastPlacement, carriesSource(part) else { return 1 }
        return motion.blob(toward: lastPlacement).reveal.sourceOpacity
    }

    private static let sameFrameThreshold: TimeInterval = 0.002

    /// This frame of the drop. Called from the views that draw it, once or
    /// more per display frame; it only moves time forward once.
    func frame(
        toward placement: GlassPillMenuPlacement,
        at time: TimeInterval
    ) -> (blob: GlassPillBlob, contentOpacity: CGFloat, outgoingOpacity: CGFloat) {
        lastPlacement = placement
        motion.carrySlide(toward: placement)
        let dt: Double
        if let last = lastFrameTime {
            let delta = time - last
            dt = delta >= Self.sameFrameThreshold ? min(delta, 1.0 / 30) : 0
        } else if !reduceMotion, let startedAt = transitionStartedAt, time >= startedAt, time - startedAt < 0.2 {
            dt = min(max(time - startedAt, 1.0 / 120), 1.0 / 30)
        } else {
            dt = 0
        }
        if reduceMotion {
            motion.calm(open: isOpen, dt: dt)
        } else if dt > 0 {
            motion.advance(open: isOpen, dt: dt)
        }
        if lastFrameTime == nil || dt > 0 {
            lastFrameTime = time
            transitionStartedAt = nil
        }
        if motion.slideFrom == nil { outgoing = nil }
        if !isOpen, motion.isSettled(open: false), (!reduceMotion || motion.fade <= 0) {
            forgetWhenClosed()
        } else if isOpen, motion.isSettled(open: true), (!reduceMotion || motion.fade >= 1) {
            pauseWhenSettled()
        }
        // The rows' own reveal rides on the blob (`GlassPillBlob.reveal`);
        // these are the dissolves while the drop slides between parts, or
        // Reduce Motion's in place of all travel.
        return (
            motion.blob(toward: placement),
            reduceMotion ? motion.fadeOpacity : motion.slideOpacity,
            outgoing == nil ? 0 : motion.outgoingOpacity
        )
    }

    /// Once the drop is back in the pill there is nothing left to draw.
    private func forgetWhenClosed() {
        guard !forgetScheduled else { return }
        forgetScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.forgetScheduled = false
            if !self.isOpen, self.motion.isSettled(open: false), (!self.reduceMotion || self.motion.fade <= 0) {
                self.motion = GlassPillMotion()
                self.lastPlacement = nil
                self.lastContent = nil
                self.outgoing = nil
                self.lastFrameTime = nil
                self.transitionStartedAt = nil
                self.zone = nil
                self.isAnimating = false
            }
        }
    }

    /// Once the drop has come to rest open, pause the driving TimelineView until
    /// another zone or close transition begins.
    private func pauseWhenSettled() {
        guard isAnimating, !pauseScheduled else { return }
        pauseScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pauseScheduled = false
            if self.isOpen, self.motion.isSettled(open: true), (!self.reduceMotion || self.motion.fade >= 1) {
                self.lastFrameTime = nil
                self.transitionStartedAt = nil
                self.isAnimating = false
            }
        }
    }

    private func setHovered(_ key: String, _ hovering: Bool) {
        if hovering {
            hovered.insert(key)
            closeTask?.cancel()
            closeTask = nil
        } else {
            hovered.remove(key)
            scheduleClose()
        }
    }

    private func scheduleClose() {
        guard hovered.isEmpty, isOpen, closeTask == nil else { return }
        closeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.closeGrace)
            guard let self, !Task.isCancelled else { return }
            self.closeTask = nil
            if self.hovered.isEmpty, self.isOpen, let resting = self.restingZone {
                // Back to the words: the same drop slides home.
                if self.zone != resting {
                    self.openZone(resting, openedByResting: true)
                } else {
                    self.isOpenedByResting = true
                }
                return
            }
            if self.hovered.isEmpty, self.isOpen {
                self.isOpen = false
                self.isOpenedByResting = false
                if self.lastFrameTime == nil {
                    self.transitionStartedAt = Date.timeIntervalSinceReferenceDate
                }
                self.isAnimating = true
                self.onOpenStateChanged?()
            }
        }
    }
}

/// A menu's contents riding on the drop. Type and icons are never stretched:
/// the rows sit where they will rest, rise and bounce with the drop's bottom
/// edge, and are seen through the drop's own body, so the menu opens like a
/// window starting at the part of the pill it grew from. While the drop is
/// still smaller than the menu the rows sit a touch small (one uniform
/// scale); what is in them arrives with the drop (see `GlassPillMenuReveal`).
struct GlassPillMenuHost<Content: View>: View {
    let blob: GlassPillBlob
    var opacity: CGFloat
    /// Off when the pill shows another glyph than the icon this menu
    /// carries (see `GlassPillMenuReveal.carriesSource`).
    var carriesSource = true
    var edge: GlassPillGooShape.DropEdge = .above
    var pillHeight: CGFloat = GlassPillMetrics.height
    @ViewBuilder var content: () -> Content

    /// The smallest the rows ever get, as a uniform scale.
    static var minScale: CGFloat { 0.94 }
    /// How soft the rows are while one menu cross-fades into another (pt).
    static var maxBlur: CGFloat { 2.5 }

    /// One scale for both axes: the drop's size against the menu's (the
    /// geometric mean of the two ratios), held between `minScale` and 1.
    /// Exactly 1 once the drop is at rest, so the rows land on whole points.
    static func contentScale(rect: CGRect, target: CGRect) -> CGFloat {
        guard target.width > 0, target.height > 0 else { return 1 }
        let ratio = ((rect.width / target.width) * (rect.height / target.height)).squareRoot()
        guard ratio < 0.999 else { return 1 }
        return max(minScale, ratio)
    }

    static func contentBlur(opacity: CGFloat) -> CGFloat {
        let t = 1 - min(max(opacity, 0), 1)
        return t < 0.001 ? 0 : maxBlur * t
    }

    /// The drop's body in the content's own coordinates: the content is laid
    /// out at the menu's size, across where the menu rests and anchored to
    /// the edge nearest the pill/circle.
    static func window(
        rect: CGRect,
        target: CGRect,
        edge: GlassPillGooShape.DropEdge = .above
    ) -> CGRect {
        CGRect(
            x: rect.minX - target.minX,
            y: edge == .below ? 0 : (target.height - rect.height),
            width: rect.width,
            height: rect.height
        )
    }

    var body: some View {
        let target = blob.placement.target
        let rect = blob.rect
        let window = Self.window(rect: rect, target: target, edge: edge)
        var reveal = blob.reveal(edge: edge)
        reveal.carriesSource = carriesSource
        let yOffset = edge == .below ? (pillHeight - rect.maxY) : (rect.maxY - target.height)
        return content()
            .environment(\.glassPillMenuReveal, reveal)
            // Rows ride the drop's near-pill edge, also while it changes
            // height on its way to another menu's size.
            .frame(width: target.width, height: target.height, alignment: edge == .below ? .top : .bottom)
            .scaleEffect(
                blob.steady ? 1 : Self.contentScale(rect: rect, target: target),
                anchor: UnitPoint(x: target.width > 0 ? window.midX / target.width : 0.5, y: edge == .below ? 0 : 1)
            )
            .blur(radius: Self.contentBlur(opacity: opacity))
            .mask {
                // The drop's own body, corners and all.
                Path(GlassPillCorner(radius: blob.cornerRadius, in: window.size).roundedRect(window))
            }
            .opacity(opacity)
            .offset(x: target.minX, y: yOffset)
    }
}

/// One choice in a hover menu: an icon slot that lines up with the disc or
/// the mic below it, a name, and a check on the one in use.
struct GlassPillMenuRow<Icon: View>: View {
    let title: String
    var detail: String? = nil
    var isSelected = false
    /// 0 while this row's icon is being carried up from the pill.
    var iconOpacity: CGFloat = 1
    /// The mic's menu is the model's in a mirror: its icons sit on the right,
    /// directly above the pill's mic, and names read in toward them.
    var mirrored = false
    var action: () -> Void
    @ViewBuilder var icon: () -> Icon

    @State private var isHovered = false
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: GlassPillMetrics.gap) {
                if mirrored {
                    check
                    if let detail { detailLabel(detail) }
                    Spacer(minLength: 0)
                    titleLabel
                    iconSlot
                } else {
                    iconSlot
                    titleLabel
                    Spacer(minLength: 0)
                    if let detail { detailLabel(detail) }
                    check
                }
            }
            .padding(.horizontal, GlassPillMenuGeometry.rowInset)
            .frame(height: GlassPillMenuGeometry.rowHeight)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(
                    cornerRadius: GlassPillMenuGeometry.cornerRadius - GlassPillMenuGeometry.padding,
                    style: .continuous
                )
                .fill(palette.rowHover.opacity(isHovered ? 1 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in isHovered = hovering }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(detail.map { "\(title), \($0)" } ?? title)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private var iconSlot: some View {
        icon()
            .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
            .opacity(iconOpacity)
    }

    private var titleLabel: some View {
        Text(title)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(isSelected ? palette.rowTitleSelected : palette.rowTitle)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private func detailLabel(_ detail: String) -> some View {
        Text(detail)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(palette.detail)
            .lineLimit(1)
            .fixedSize()
    }

    private var check: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(palette.check)
            .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
            .opacity(isSelected ? 1 : 0)
    }
}

/// A model you could switch to from the pill.
struct GlassPillModelOption: Identifiable, Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case ready
        case downloaded
        case loading
        case downloading(Double)
        case needsDownload(sizeLabel: String)
    }

    let id: String
    let name: String
    let vendor: SpeechModelVendor
    let isActive: Bool
    var status: Status = .downloaded

    var statusDetail: String? {
        switch status {
        case .ready, .downloaded:
            return nil
        case .loading:
            return "Loading…"
        case .downloading(let progress):
            let pct = Int((min(max(progress, 0), 1) * 100).rounded())
            return "\(pct)%"
        case .needsDownload(let sizeLabel):
            return sizeLabel.isEmpty ? "Download" : "↓ \(sizeLabel)"
        }
    }

    /// Models that are on this Mac (so a switch is instant), the one in use
    /// first in its usual place and always listed.
    static func listed(
        _ models: [(id: String, name: String, isDownloaded: Bool)],
        activeID: String?,
        vendor: (String) -> SpeechModelVendor,
        limit: Int = GlassPillMenuGeometry.maxRows
    ) -> [GlassPillModelOption] {
        let usable = models.filter { $0.isDownloaded || $0.id == activeID }
        var listed = Array(usable.prefix(max(1, limit)))
        if let activeID, !listed.contains(where: { $0.id == activeID }),
           let active = usable.first(where: { $0.id == activeID }) {
            listed[listed.count - 1] = active
        }
        return listed.map {
            GlassPillModelOption(id: $0.id, name: $0.name, vendor: vendor($0.id), isActive: $0.id == activeID)
        }
    }

    /// Lists downloaded/active models first, followed by models available to
    /// download (with size cue), while keeping the active model visible.
    static func listedWithAvailability(
        _ models: [(id: String, name: String, status: Status)],
        activeID: String?,
        vendor: (String) -> SpeechModelVendor,
        limit: Int = GlassPillMenuGeometry.maxRows
    ) -> [GlassPillModelOption] {
        let local = models.filter {
            if $0.id == activeID { return true }
            switch $0.status {
            case .ready, .downloaded, .loading, .downloading: return true
            case .needsDownload: return false
            }
        }
        let remote = models.filter {
            if $0.id == activeID { return false }
            if case .needsDownload = $0.status { return true }
            return false
        }
        let ordered = local + remote
        var listed = Array(ordered.prefix(max(1, limit)))
        if let activeID, !listed.contains(where: { $0.id == activeID }),
           let active = ordered.first(where: { $0.id == activeID }) {
            listed[listed.count - 1] = active
        }
        return listed.map {
            GlassPillModelOption(
                id: $0.id,
                name: $0.name,
                vendor: vendor($0.id),
                isActive: $0.id == activeID,
                status: $0.status
            )
        }
    }
}

/// Pulsing colored dot indicating channel source and live signal energy.
struct GlassPillListeningDot: View {
    let color: Color
    var levelProvider: (@MainActor () -> Float)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let levelProvider, !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 15.0)) { _ in
                let level = min(max(Double(levelProvider()), 0), 1)
                let scale = 1.0 + 0.35 * level
                let glowOpacity = 0.18 + 0.52 * level
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
                    .scaleEffect(scale)
                    .shadow(color: color.opacity(glowOpacity), radius: 2.5)
                    .frame(width: 10, height: 10)
            }
        } else {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
                .frame(width: 10, height: 10)
        }
    }
}

/// Action triggered from the compact hover bar above the meeting recording disc.
enum GlassPillMeetingQuickAction: Equatable, Sendable {
    case togglePause
    case flag
    case stop
    case toggleNotes
}

/// What a hover menu holds.
enum GlassPillMenuContent: Equatable {
    case models([GlassPillModelOption])
    case meetingQuickBar(isPaused: Bool, isNotesOpen: Bool)
    case mics([MicSwitcherOption], pendingName: String?, isNoisy: Bool = false, reservesNoteSpace: Bool = false)
    case meetingMics([MicSwitcherOption], listeningFrom: GlassPillListeningFrom)
    /// What you've said so far, or how to stop when there are no words yet.
    case words(String, isHint: Bool)
    /// The room is too loud to hear you over: out for a moment by itself.
    case noise
    /// A problem and its fix, out of the hazard in the right disc.
    case issue(GlassPillIssue)
    /// Something Resonant just remembered, on one quiet row.
    case whisper(GlassPillWhisper)

    static let wordsFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    static let wordsInset: CGFloat = GlassPillMetrics.textInset
    /// The words bubble is one row, never two. It reaches past the pill on
    /// both sides as you speak, up to the menu's 233 plus the pill's 34.
    static let wordsMaxWidth: CGFloat = GlassPillMenuGeometry.width + GlassPillMetrics.height
    /// How far in from each edge overflowing words dissolve (blur, then fade):
    /// a pill height (34) where old words leave, a disc (21) where new ones arrive.
    static let wordsLeadingFeather: CGFloat = GlassPillMetrics.height
    static let wordsTrailingFeather: CGFloat = GlassPillMetrics.disc

    /// The width of `text` on one line in the words font.
    static func wordsTextWidth(_ text: String) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: wordsFont]).width)
    }

    /// The bubble that holds `text` on one row: the pill's height, as wide
    /// as the words (in steps of 8 so it does not tremble with every
    /// letter), up to `wordsMaxWidth`.
    static func wordsSize(_ text: String) -> CGSize {
        let natural = wordsTextWidth(text) + 2 * wordsInset + 1
        let step = GlassPillMetrics.gap
        return CGSize(
            width: min(wordsMaxWidth, (natural / step).rounded(.up) * step),
            height: GlassPillMetrics.height
        )
    }

    /// True when `text` is wider than the bubble can show: it streams,
    /// anchored on its newest words, and dissolves at both edges.
    static func wordsOverflow(_ text: String) -> Bool {
        wordsTextWidth(text) > wordsMaxWidth - 2 * wordsInset
    }
    static let noteHeight: CGFloat = 21
    static let listeningHeaderHeight: CGFloat = 54
    static let maxMeetingMicRows = 3
    static let quickBarWidth: CGFloat = 200

    var prefersCentredMenu: Bool {
        switch self {
        case .meetingQuickBar, .issue, .words, .noise, .whisper: true
        case .models, .mics, .meetingMics: false
        }
    }

    /// The line under the mics. A pick just made outranks the noise: it is
    /// what the person did about it.
    static func micsNote(pendingName: String?, isNoisy: Bool) -> String? {
        if pendingName != nil { return "Switches when you next start talking" }
        return isNoisy ? RecordingNoiseCopy.note : nil
    }

    /// True only when the mic menu actually renders the loud-noise footer note
    /// (at least one selectable device and not overridden by a pending pick).
    static func micsShowsNoiseFooter(
        options: [MicSwitcherOption],
        pendingName: String?,
        isNoisy: Bool
    ) -> Bool {
        !options.isEmpty && micsNote(pendingName: pendingName, isNoisy: isNoisy) == RecordingNoiseCopy.note
    }

    /// Caps displayed microphones so a 21 pt footer note never pushes the drop
    /// past `GlassPillGooShape.topMargin` (164 pt) or the 210 pt pill panel,
    /// while keeping the currently selected microphone visible.
    static func visibleMicOptions(
        _ options: [MicSwitcherOption],
        hasNote: Bool
    ) -> [MicSwitcherOption] {
        let limit = hasNote ? max(1, GlassPillMenuGeometry.maxRows - 1) : GlassPillMenuGeometry.maxRows
        var listed = Array(options.prefix(limit))
        if !listed.contains(where: \.isSelected),
           let selected = options.first(where: \.isSelected),
           !listed.isEmpty {
            listed[listed.count - 1] = selected
        }
        return listed
    }

    /// True when the drop contains clickable controls and should capture pointer events.
    /// Purely informational drops (live words, hold hints, non-actionable whispers) stay click-through.
    var isInteractive: Bool {
        switch self {
        case .models, .mics, .meetingMics, .meetingQuickBar:
            return true
        case .issue(let issue):
            return issue.isInteractive
        case .whisper(let whisper):
            return !whisper.whisper.actions(hovered: true).isEmpty
        case .words, .noise:
            return false
        }
    }
    var size: CGSize {
        let width = GlassPillMenuGeometry.width
        switch self {
        case .models(let options):
            return CGSize(width: width, height: GlassPillMenuGeometry.menuHeight(rows: options.count))
        case .meetingQuickBar:
            return CGSize(width: Self.quickBarWidth, height: GlassPillMetrics.height)
        case .mics(let options, let pendingName, let isNoisy, let reservesNoteSpace):
            let hasNote = Self.micsNote(pendingName: pendingName, isNoisy: isNoisy) != nil
            let reservesSpace = reservesNoteSpace || hasNote
            let visible = Self.visibleMicOptions(options, hasNote: reservesSpace)
            return CGSize(
                width: width,
                height: GlassPillMenuGeometry.menuHeight(rows: visible.count, extra: reservesSpace ? Self.noteHeight : 0)
            )
        case .meetingMics(let options, _):
            let rows = min(options.count, Self.maxMeetingMicRows)
            return CGSize(
                width: width,
                height: CGFloat(rows) * GlassPillMenuGeometry.rowHeight
                    + 2 * GlassPillMenuGeometry.padding
                    + Self.listeningHeaderHeight
            )
        case .issue(let issue):
            return issue.size
        case .words(let text, _):
            // Always one row, exactly as tall as the pill.
            return Self.wordsSize(text)
        case .noise:
            return RecordingNoiseLayout.dropSize
        case .whisper(let whisper):
            return whisper.size
        }
    }
}

/// Your words on one row above the pill. When they fit they sit crisp in
/// the middle of the bubble. Once they overflow they are anchored on the
/// newest word, at the right; older words glide left as you speak and
/// dissolve through a soft blur and fade at the left edge, new ones come in
/// through the same at the right. Never two lines, never an ellipsis.
struct GlassPillWordsStream: View {
    let text: String
    var isHint = false

    @Environment(\.glassPillPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// How far right the words still are from their place, while they glide.
    @State private var glide: CGFloat = 0

    /// The blur at the very edge, where a word is leaving or arriving.
    static let edgeBlur: CGFloat = 2.5
    /// How the words glide left as new ones arrive.
    static let glideAnimation = Animation.spring(response: 0.42, dampingFraction: 0.92)

    var body: some View {
        let inset = GlassPillMenuContent.wordsInset
        let line = Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(isHint ? palette.hint : palette.primary)
            .lineLimit(1)
            .fixedSize()
        GeometryReader { proxy in
            let size = proxy.size
            let overflows = GlassPillMenuContent.wordsTextWidth(text) > size.width - 2 * inset + 0.5
            if overflows {
                let stream = line
                    .offset(x: glide)
                    .padding(.trailing, GlassPillMenuContent.wordsTrailingFeather)
                    .frame(width: size.width, height: size.height, alignment: .trailing)
                ZStack {
                    // Soft at the edges...
                    stream
                        .blur(radius: Self.edgeBlur)
                        .mask { Self.edgeMask(width: size.width, sharp: false) }
                    // ...crisp everywhere else.
                    stream
                        .mask { Self.edgeMask(width: size.width, sharp: true) }
                }
                .frame(width: size.width, height: size.height)
                .clipped()
            } else {
                line.frame(width: size.width, height: size.height, alignment: .center)
            }
        }
        .onChange(of: text) { old, new in
            guard !reduceMotion, GlassPillMenuContent.wordsOverflow(new) else { return }
            let distance = Self.appendedWidth(from: old, to: new)
            guard distance > 0.5 else { return }
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still) { glide = distance }
            DispatchQueue.main.async {
                withAnimation(Self.glideAnimation) { glide = 0 }
            }
        }
        .accessibilityElement()
        .accessibilityLabel(text)
    }

    /// The crisp layer is clear at both edges and opaque between; the soft
    /// layer peaks just inside each edge and is clear at the very edge and
    /// in the middle, so a word blurs, then fades, as it leaves.
    static func edgeMask(width: CGFloat, sharp: Bool) -> LinearGradient {
        let stops = edgeStops(width: width, sharp: sharp)
        return LinearGradient(
            stops: stops.map { Gradient.Stop(color: .white.opacity($0.opacity), location: $0.location) },
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    static func edgeStops(width: CGFloat, sharp: Bool) -> [(location: CGFloat, opacity: Double)] {
        guard width > 0 else { return [(0, 1), (1, 1)] }
        let lead = min(GlassPillMenuContent.wordsLeadingFeather / width, 0.45)
        let trail = min(GlassPillMenuContent.wordsTrailingFeather / width, 0.45)
        if sharp {
            return [(0, 0), (lead * 0.25, 0), (lead, 1), (1 - trail, 1), (1 - trail * 0.25, 0), (1, 0)]
        }
        return [
            (0, 0), (lead * 0.25, 0.8), (lead * 0.65, 0.4), (lead, 0),
            (1 - trail, 0), (1 - trail * 0.65, 0.4), (1 - trail * 0.25, 0.8), (1, 0),
        ]
    }

    /// How much wider the words got at their end since `old`: how far the
    /// older words have to glide left. 0 when the words were rewritten
    /// rather than added to (they settle in place).
    static func appendedWidth(from old: String, to new: String) -> CGFloat {
        guard !old.isEmpty, new != old else { return 0 }
        if new.hasPrefix(old) {
            return GlassPillMenuContent.wordsTextWidth(new) - GlassPillMenuContent.wordsTextWidth(old)
        }
        // The start may have been trimmed away: find where the old words
        // ended and measure what came after.
        let tail = old.split(separator: " ").suffix(2).joined(separator: " ")
        guard !tail.isEmpty, let range = new.range(of: tail, options: .backwards) else { return 0 }
        let added = new[range.upperBound...]
        guard !added.isEmpty else { return 0 }
        return GlassPillMenuContent.wordsTextWidth(String(added))
    }
}

/// The inside of a problem's drop: what is wrong (and any detail or
/// progress) set from the leading edge, a quiet `×` in the corner, and the
/// actions as tiles along the bottom. Every measure comes from
/// `GlassPillIssue.layout`, so the drop is exactly as large as its contents.
struct GlassPillIssueDropView: View {
    let issue: GlassPillIssue
    var onFix: (GlassPillIssue.Solution) -> Void = { _ in }
    var onDismiss: () -> Void = {}

    @Environment(\.glassPillMenuReveal) private var reveal
    @Environment(\.glassPillPalette) private var palette

    private typealias M = GlassPillIssue.LayoutMetrics

    var body: some View {
        let layout = issue.layout
        // Nothing is shown until the drop can hold it whole: no word is
        // ever cut by the edge, and the fix never shows before its drop.
        let fit = GlassPillIssue.fit(drop: reveal.drop.size, full: layout.size)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: M.percentGap) {
                Text(issue.message)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.primary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(layout.messageLines)
                    .truncationMode(.tail)
                    .frame(width: layout.messageColumnWidth, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                if layout.percentInHeader {
                    percent
                }
            }
            .frame(height: layout.messageHeight, alignment: .center)
            .padding(.leading, M.headerHorizontalInset)
            .padding(.top, M.headerTopInset)
            .riding(reveal, centreY: layout.messageCentreY)

            if issue.hasDetail, let detail = issue.detail {
                HStack(alignment: .firstTextBaseline, spacing: M.percentGap) {
                    Text(detail)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(palette.issueDetail)
                        .multilineTextAlignment(.leading)
                        .lineLimit(layout.detailLines)
                        .truncationMode(.tail)
                        .frame(width: layout.detailColumnWidth, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if layout.showsPercent {
                        percent
                    }
                }
                .frame(height: layout.detailHeight, alignment: .center)
                .padding(.leading, M.headerHorizontalInset)
                .padding(.top, M.detailGap)
                .riding(reveal, centreY: layout.detailCentreY)
            }

            if issue.hasProgressRow {
                Group {
                    if let progress = issue.progress {
                        GlassPillIssueProgress(progress: progress, expandsToFill: true)
                    } else {
                        GlassPillIndeterminateProgress(expandsToFill: true)
                    }
                }
                .padding(.horizontal, M.headerHorizontalInset)
                .padding(.top, M.progressGap)
                .riding(reveal, centreY: layout.progressCentreY)
            }

            if issue.hasActionTiles {
                HStack(spacing: M.tileGap) {
                    ForEach(Array(issue.actions.enumerated()), id: \.offset) { index, action in
                        GlassPillIssueActionTile(
                            label: action.label,
                            icon: action.icon,
                            prominence: index == 0 ? .primary : .secondary
                        ) {
                            onFix(action)
                        }
                        .frame(width: layout.tileWidths[index])
                    }
                }
                .padding(.horizontal, M.footerGutter)
                .padding(.top, M.actionGap)
                .padding(.bottom, M.footerGutter)
                .riding(reveal, centreY: layout.tilesCentreY)
            } else {
                Color.clear.frame(width: 0, height: M.infoBottomInset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay(alignment: .topTrailing) {
            if issue.showsDismiss {
                GlassPillDismissButton(action: onDismiss)
                    .padding(.top, M.dismissEdgeInset)
                    .padding(.trailing, M.dismissEdgeInset)
                    .riding(reveal, centreY: M.dismissEdgeInset + M.dismissHitSize / 2)
            }
        }
        .opacity(fit)
        .blur(radius: 3 * (1 - fit))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(issue.message)
    }
}

private extension GlassPillIssueDropView {
    /// How far a download has got, in tabular digits so it never shifts.
    @ViewBuilder
    var percent: some View {
        if let progress = issue.progress {
            Text("\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(palette.progressLabel)
                .lineLimit(1)
                .frame(width: GlassPillIssue.percentWidth, alignment: .trailing)
                .accessibilityHidden(true)
        }
    }
}

private extension View {
    /// A part of a problem's drop comes into focus once the drop's edge has
    /// passed its middle, rising the last few points into place.
    func riding(_ reveal: GlassPillMenuReveal, centreY: CGFloat) -> some View {
        let shown = reveal.opacity(centreY: centreY)
        let lift = (1 - shown) * GlassPillMenuReveal.rowLift
        return opacity(shown).offset(y: reveal.edge == .below ? -lift : lift)
    }
}

/// The inside of a hover menu. The glass behind it is `GlassPillSurface`.
struct GlassPillMenuView: View {
    let content: GlassPillMenuContent
    var liveAudioMeter: MeetingLiveAudioMeter? = nil
    var mirroredOverride: Bool? = nil
    var onPickModel: (GlassPillModelOption) -> Void = { _ in }
    var onMeetingAction: (GlassPillMeetingQuickAction) -> Void = { _ in }
    var onPickMic: (MicSwitcherOption) -> Void = { _ in }
    var onFix: (GlassPillIssue.Solution) -> Void = { _ in }
    var onDismissIssue: () -> Void = {}
    var onWhisperAction: (MemoryWhisper.Action) -> Void = { _ in }

    @Environment(\.glassPillMenuReveal) private var reveal
    @Environment(\.glassPillPalette) private var palette

    /// The mark in the disc is drawn at full size; a row's at 13/15 of it.
    static let modelIconScale: CGFloat = 13.0 / 15.0
    /// The pill's mic glyph is 12pt; a row's is 11pt.
    static let micIconSize: CGFloat = 11
    static let pillMicIconSize: CGFloat = 12

    var body: some View {
        switch content {
        case .models(let options):
            let active = options.firstIndex(where: \.isActive)
            let mirrored = mirroredOverride ?? false
            VStack(spacing: 0) {
                ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                    GlassPillMenuRow(
                        title: option.name,
                        detail: option.statusDetail,
                        isSelected: option.isActive,
                        iconOpacity: reveal.iconOpacity(row: index, active: active),
                        mirrored: mirrored,
                        action: { onPickModel(option) }
                    ) {
                        Self.modelIcon(option.vendor)
                    }
                    .glassPillMaterialise(reveal, row: index, of: options.count)
                }
            }
            .padding(GlassPillMenuGeometry.padding)
            .mask { GlassPillWipe(reveal: reveal) }
            .overlay {
                if reveal.carrying, let active {
                    carried(row: active, startScale: 1 / Self.modelIconScale, mirrored: mirrored) {
                        Self.modelIcon(options[active].vendor)
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Speech model")

        case .meetingQuickBar(let isPaused, let isNotesOpen):
            GlassPillMeetingQuickBar(
                isPaused: isPaused,
                isNotesOpen: isNotesOpen,
                onAction: onMeetingAction
            )
            .glassPillMaterialise(reveal, centreY: GlassPillMetrics.height / 2)
            .mask { GlassPillWipe(reveal: reveal) }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Meeting controls")

        case .mics(let options, let pendingName, let isNoisy, let reservesNoteSpace):
            let note = GlassPillMenuContent.micsNote(pendingName: pendingName, isNoisy: isNoisy)
            let reservesSpace = reservesNoteSpace || note != nil
            let visibleOptions = GlassPillMenuContent.visibleMicOptions(options, hasNote: reservesSpace)
            let active = visibleOptions.firstIndex(where: \.isSelected)
            let count = visibleOptions.count + (reservesSpace ? 1 : 0)
            let mirrored = mirroredOverride ?? true
            VStack(spacing: 0) {
                ForEach(Array(visibleOptions.enumerated()), id: \.element.id) { index, option in
                    GlassPillMenuRow(
                        title: MicLabelFormatter.compactName(option.name, maxCharacters: 26).isEmpty
                            ? option.name
                            : MicLabelFormatter.compactName(option.name, maxCharacters: 26),
                        isSelected: option.isSelected,
                        iconOpacity: reveal.iconOpacity(row: index, active: active),
                        mirrored: mirrored,
                        action: { onPickMic(option) }
                    ) {
                        Self.micIcon(selected: option.isSelected, palette: palette)
                    }
                    .glassPillMaterialise(reveal, row: index, of: count)
                }
                if reservesSpace {
                    Text(note ?? "")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(pendingName == nil ? palette.warning : palette.detail)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: mirrored ? .trailing : .leading)
                        .padding(.horizontal, GlassPillMenuGeometry.rowInset)
                        .frame(height: GlassPillMenuContent.noteHeight)
                        .opacity(note == nil ? 0 : 1)
                        .accessibilityHidden(note == nil)
                        .glassPillMaterialise(reveal, row: count - 1, of: count)
                }
            }
            .padding(GlassPillMenuGeometry.padding)
            .mask { GlassPillWipe(reveal: reveal) }
            .overlay {
                if reveal.carrying, let active {
                    carried(row: active, startScale: Self.pillMicIconSize / Self.micIconSize, mirrored: mirrored) {
                        Self.micIcon(selected: true, palette: palette)
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Microphone")

        case .meetingMics(let options, let listeningFrom):
            let visibleOptions = Array(options.prefix(GlassPillMenuContent.maxMeetingMicRows))
            let totalCount = visibleOptions.count + 1
            let mirrored = mirroredOverride ?? true
            VStack(spacing: 0) {
                Self.meetingListeningFromHeader(listeningFrom, palette: palette, liveAudioMeter: liveAudioMeter)
                    .frame(height: GlassPillMenuContent.listeningHeaderHeight, alignment: .top)
                    .glassPillMaterialise(reveal, row: 0, of: totalCount)

                ForEach(Array(visibleOptions.enumerated()), id: \.element.id) { index, option in
                    GlassPillMenuRow(
                        title: MicLabelFormatter.compactName(option.name, maxCharacters: 26).isEmpty
                            ? option.name
                            : MicLabelFormatter.compactName(option.name, maxCharacters: 26),
                        isSelected: option.isSelected,
                        iconOpacity: 1,
                        mirrored: mirrored,
                        action: { onPickMic(option) }
                    ) {
                        Self.micIcon(selected: option.isSelected, palette: palette)
                    }
                    .glassPillMaterialise(reveal, row: index + 1, of: totalCount)
                }
            }
            .padding(GlassPillMenuGeometry.padding)
            .mask { GlassPillWipe(reveal: reveal) }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Listening sources and microphone")

        case .issue(let issue):
            GlassPillIssueDropView(issue: issue, onFix: onFix, onDismiss: onDismissIssue)

        case .words(let text, let isHint):
            GlassPillWordsStream(text: text, isHint: isHint)
                .glassPillMaterialise(reveal, centreY: GlassPillMetrics.height / 2)
                .mask { GlassPillWipe(reveal: reveal) }

        case .noise:
            GlassPillNoiseNotice()
                .glassPillMaterialise(reveal, centreY: GlassPillMetrics.height / 2)
                .mask { GlassPillWipe(reveal: reveal) }

        case .whisper(let whisper):
            GlassPillWhisperRow(whisper: whisper, onAction: onWhisperAction)
                .glassPillMaterialise(reveal, centreY: GlassPillMetrics.height / 2)
                .mask { GlassPillWipe(reveal: reveal) }
        }
    }

    static func modelIcon(_ vendor: SpeechModelVendor) -> some View {
        GlassPillVendorMark(vendor: vendor, scale: modelIconScale)
    }

    static func micIcon(selected: Bool, palette: GlassPillPalette = .darkHud) -> some View {
        Image(systemName: "mic")
            .font(.system(size: micIconSize, weight: .medium))
            .foregroundStyle(selected ? palette.micSelected : palette.micUnselected)
    }

    private func meetingListeningFromHeader(_ listeningFrom: GlassPillListeningFrom) -> some View {
        Self.meetingListeningFromHeader(listeningFrom, palette: palette, liveAudioMeter: liveAudioMeter)
    }

    static func meetingListeningFromHeader(
        _ listeningFrom: GlassPillListeningFrom,
        palette: GlassPillPalette,
        liveAudioMeter: MeetingLiveAudioMeter?
    ) -> some View {
        let micColor: Color = listeningFrom.micStatus == .silentWarning
            ? palette.warning
            : GlassPillMeetingColors.micAccent
        let systemColor: Color = switch listeningFrom.systemStatus {
        case .active: GlassPillMeetingColors.systemAccent
        case .silentWarning: palette.warning
        case .disabled: palette.detail
        }

        return VStack(alignment: .leading, spacing: 3) {
            Text("LISTENING FROM")
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(palette.detail)

            HStack(spacing: 6) {
                GlassPillListeningDot(
                    color: micColor,
                    levelProvider: listeningFrom.micStatus == .silentWarning
                        ? nil
                        : liveAudioMeter.map { meter in { meter.micLevel } }
                )
                Text("You")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.detail)
                Spacer(minLength: 6)
                Text(listeningFrom.micLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(listeningFrom.micStatus == .silentWarning ? palette.warning : palette.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.trailing, GlassPillMetrics.disc + GlassPillMetrics.gap)

            HStack(spacing: 6) {
                GlassPillListeningDot(
                    color: systemColor,
                    levelProvider: (listeningFrom.systemStatus == .disabled || listeningFrom.systemStatus == .silentWarning)
                        ? nil
                        : liveAudioMeter.map { meter in { meter.systemLevel } }
                )
                Text("Them")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.detail)
                Spacer(minLength: 6)
                Text(listeningFrom.systemLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(listeningFrom.systemStatus == .silentWarning ? palette.warning : palette.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.trailing, GlassPillMetrics.disc + GlassPillMetrics.gap)

            Rectangle()
                .fill(palette.fixBorder)
                .frame(height: 0.5)
                .padding(.top, 2)
        }
        .padding(.horizontal, GlassPillMenuGeometry.rowInset)
    }

    /// The active row's icon on its own, travelling from the middle of the
    /// part of the pill it grew from, straight up to its row. Drawn over
    /// the rows' soft edge: it is inside the drop from the first frame.
    private func carried<Icon: View>(row: Int, startScale: CGFloat, mirrored: Bool = false, @ViewBuilder icon: () -> Icon) -> some View {
        let icon = icon()
        return GeometryReader { proxy in
            let disc = GlassPillMetrics.disc
            let padding = GlassPillMenuGeometry.padding
            let slot = padding + GlassPillMenuGeometry.rowInset + disc / 2
            let rowCentre = CGPoint(
                x: mirrored ? proxy.size.width - slot : slot,
                y: padding + CGFloat(row) * GlassPillMenuGeometry.rowHeight + GlassPillMenuGeometry.rowHeight / 2
            )
            icon
                .frame(width: disc, height: disc)
                .scaleEffect(reveal.carriedScale(from: startScale) / max(reveal.scale, 0.01))
                .position(reveal.carriedCentre(row: rowCentre))
                .opacity(reveal.carriedOpacity)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The soft edge names are uncovered by as the drop spreads (see
/// `GlassPillMenuReveal.wipe`). Nothing at all once the drop is at rest.
struct GlassPillWipe: View {
    let reveal: GlassPillMenuReveal

    var body: some View {
        if reveal.isWiping, reveal.size.width > 0 {
            let wipe = reveal.wipe
            let width = reveal.size.width
            LinearGradient(
                stops: [
                    .init(color: .clear, location: min(max(wipe.clear.lowerBound / width, 0), 1)),
                    .init(color: .black, location: min(max(wipe.full.lowerBound / width, 0), 1)),
                    .init(color: .black, location: min(max(wipe.full.upperBound / width, 0), 1)),
                    .init(color: .clear, location: min(max(wipe.clear.upperBound / width, 0), 1)),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        } else {
            Color.black
        }
    }
}

extension View {
    /// A row coming into focus as the drop grows tall enough to hold it:
    /// opacity, a little blur and a short rise, all from the same number.
    func glassPillMaterialise(_ reveal: GlassPillMenuReveal, row index: Int, of count: Int) -> some View {
        self
            .opacity(reveal.rowOpacity(index, of: count))
            .blur(radius: reveal.rowBlur(index, of: count))
            .offset(y: reveal.rowOffset(index, of: count))
    }

    func glassPillMaterialise(_ reveal: GlassPillMenuReveal, centreY: CGFloat) -> some View {
        let opacity = reveal.opacity(centreY: centreY)
        let blur = (1 - opacity) * GlassPillMenuReveal.rowBlur
        let lift = (1 - opacity) * GlassPillMenuReveal.rowLift
        return self
            .opacity(opacity)
            .blur(radius: blur < 0.01 ? 0 : blur)
            .offset(y: reveal.edge == .below ? -lift : lift)
    }
}

// MARK: - Meeting Glass Pill

enum GlassPillMeetingColors {
    static let crimson = Color(red: 1.0, green: 69.0 / 255.0, blue: 58.0 / 255.0)
    static let savedEmerald = Color(red: 0.19, green: 0.82, blue: 0.35)
    static let micAccent = Color(red: 238.0 / 255.0, green: 106.0 / 255.0, blue: 58.0 / 255.0)
    static let systemAccent = Color(red: 185.0 / 255.0, green: 164.0 / 255.0, blue: 242.0 / 255.0)
}

/// Geometrically centered two-bar pause glyph avoiding SF Symbol bounding-box drift in small discs and pills.
struct GlassPillPauseGlyph: View {
    var barWidth: CGFloat = 2.0
    var barHeight: CGFloat = 8.0
    var gap: CGFloat = 2.0
    var cornerRadius: CGFloat = 0.75
    var color: Color

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Canvas { graphics, size in
            let scale = max(1, displayScale)
            let snap: (CGFloat) -> CGFloat = { ($0 * scale).rounded(.down) / scale }
            let totalWidth = 2 * barWidth + gap
            let leftX = snap((size.width - totalWidth) / 2)
            let rightX = leftX + barWidth + gap
            let topY = snap((size.height - barHeight) / 2)
            let leftBar = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .path(in: CGRect(x: leftX, y: topY, width: barWidth, height: barHeight))
            let rightBar = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .path(in: CGRect(x: rightX, y: topY, width: barWidth, height: barHeight))
            graphics.fill(leftBar, with: .color(color))
            graphics.fill(rightBar, with: .color(color))
        }
        .accessibilityHidden(true)
    }
}

/// Compact 34pt hover bar above the meeting recording disc (`Pause · Notes ┃ Stop`, or `Pause · Flag · Notes ┃ Stop` in Glass Circle; 2-click armed Stop).
struct GlassPillMeetingQuickBar: View {
    static let flagPauseSlotWidth: CGFloat = 62
    static let flagButtonSlotWidth: CGFloat = 48
    static let flagNotesSlotWidth: CGFloat = 58.5
    static let flagStopSlotWidth: CGFloat = 46
    static let flagSpacing: CGFloat = 2
    static let dividerWidth: CGFloat = 0.5

    let isPaused: Bool
    let isNotesOpen: Bool
    var showsFlag: Bool = false
    var width: CGFloat = GlassPillMenuContent.quickBarWidth
    let onAction: (GlassPillMeetingQuickAction) -> Void

    @State private var isStopArmed = false
    @State private var stopArmedAt: Date?
    @State private var isFlaggedFeedback = false
    @State private var disarmTask: Task<Void, Never>?
    @State private var flagResetTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        HStack(spacing: showsFlag ? Self.flagSpacing : 4) {
            if isStopArmed {
                GlassPillMeetingQuickBarButton(
                    title: "Cancel",
                    symbolName: nil,
                    tint: palette.detail,
                    hoverFill: palette.rowHover
                ) {
                    disarmStop()
                }
                .frame(width: 58)

                GlassPillMeetingArmedStopButton {
                    let armedElapsed = Date().timeIntervalSince(stopArmedAt ?? .distantPast)
                    guard armedElapsed >= NSEvent.doubleClickInterval else { return }
                    disarmStop()
                    onAction(.stop)
                }
            } else {
                GlassPillMeetingQuickBarButton(
                    title: isPaused ? "Resume" : "Pause",
                    symbolName: isPaused ? "play.fill" : nil,
                    usesGeometricPauseGlyph: !isPaused,
                    tint: isPaused ? GlassPillMeetingColors.crimson : palette.primary,
                    hoverFill: palette.rowHover
                ) {
                    onAction(.togglePause)
                }
                .frame(
                    width: showsFlag ? Self.flagPauseSlotWidth : nil
                )
                .frame(maxWidth: showsFlag ? nil : .infinity)

                if showsFlag {
                    GlassPillMeetingQuickBarButton(
                        title: "Flag",
                        symbolName: isFlaggedFeedback ? "checkmark" : "flag.fill",
                        tint: isFlaggedFeedback ? GlassPillMeetingColors.savedEmerald : palette.primary,
                        hoverFill: palette.rowHover
                    ) {
                        onAction(.flag)
                        triggerFlagFeedback()
                    }
                    .frame(width: Self.flagButtonSlotWidth)
                    .accessibilityValue(isFlaggedFeedback ? "Flagged" : "")
                }

                GlassPillMeetingQuickBarNotesButton(isOpen: isNotesOpen) {
                    onAction(.toggleNotes)
                }
                .frame(
                    width: showsFlag ? Self.flagNotesSlotWidth : nil
                )
                .frame(maxWidth: showsFlag ? nil : .infinity)

                Rectangle()
                    .fill(palette.fixBorder)
                    .frame(width: Self.dividerWidth, height: 14)

                GlassPillMeetingQuickBarButton(
                    title: "Stop",
                    symbolName: "stop.fill",
                    tint: GlassPillMeetingColors.crimson,
                    hoverFill: GlassPillMeetingColors.crimson.opacity(0.16)
                ) {
                    armStop()
                }
                .frame(width: showsFlag ? Self.flagStopSlotWidth : 55)
            }
        }
        .padding(GlassPillMenuGeometry.padding)
        .frame(width: width, height: GlassPillMetrics.height)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isStopArmed)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isFlaggedFeedback)
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in
                if !hovering && isStopArmed {
                    disarmStop()
                }
            }
        }
        .onDisappear {
            disarmStop()
            flagResetTask?.cancel()
            flagResetTask = nil
            isFlaggedFeedback = false
        }
    }

    private func triggerFlagFeedback() {
        isFlaggedFeedback = true
        flagResetTask?.cancel()
        flagResetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            isFlaggedFeedback = false
            flagResetTask = nil
        }
    }

    private func armStop() {
        stopArmedAt = Date()
        isStopArmed = true
        disarmTask?.cancel()
        disarmTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            stopArmedAt = nil
            isStopArmed = false
            disarmTask = nil
        }
    }

    private func disarmStop() {
        disarmTask?.cancel()
        disarmTask = nil
        stopArmedAt = nil
        isStopArmed = false
    }
}

private struct GlassPillMeetingQuickBarButton: View {
    let title: String
    let symbolName: String?
    var usesGeometricPauseGlyph: Bool = false
    let tint: Color
    let hoverFill: Color
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 4) {
                if usesGeometricPauseGlyph {
                    GlassPillPauseGlyph(cornerRadius: 0.5, color: tint)
                        .frame(width: 8, height: 10)
                } else if let symbolName {
                    Image(systemName: symbolName)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(tint)
                }
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: GlassPillMetrics.height - 2 * GlassPillMenuGeometry.padding)
            .background(
                RoundedRectangle(
                    cornerRadius: GlassPillMenuGeometry.cornerRadius - GlassPillMenuGeometry.padding,
                    style: .continuous
                )
                .fill(isHovered ? hoverFill : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in isHovered = hovering }
        }
        .clickableCursor()
    }
}

private struct GlassPillMeetingArmedStopButton: View {
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 8.5, weight: .bold))
                Text("End meeting")
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.white)
            .frame(maxWidth: .infinity)
            .frame(height: GlassPillMetrics.height - 2 * GlassPillMenuGeometry.padding)
            .background(
                RoundedRectangle(
                    cornerRadius: GlassPillMenuGeometry.cornerRadius - GlassPillMenuGeometry.padding,
                    style: .continuous
                )
                .fill(GlassPillMeetingColors.crimson.opacity(isHovered ? 1.0 : 0.88))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in isHovered = hovering }
        }
        .clickableCursor()
        .accessibilityLabel("Confirm end meeting")
    }
}

private struct GlassPillMeetingQuickBarNotesButton: View {
    let isOpen: Bool
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "note.text")
                    .font(.system(size: 10, weight: .medium))
                Text("Notes")
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(palette.primary)
            .frame(maxWidth: .infinity)
            .frame(height: GlassPillMetrics.height - 2 * GlassPillMenuGeometry.padding)
            .background(
                RoundedRectangle(
                    cornerRadius: GlassPillMenuGeometry.cornerRadius - GlassPillMenuGeometry.padding,
                    style: .continuous
                )
                .fill(isHovered ? palette.rowHover : (isOpen ? palette.fixFill : .clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in isHovered = hovering }
        }
        .clickableCursor()
        .accessibilityLabel(isOpen ? "Hide floating notes" : "Take floating notes")
    }
}

/// Left disc when the Glass pill is hosting a meeting: recording dot, pause bars, saving spinner, or error marker.
struct GlassPillMeetingRecordDisc: View {
    enum Phase: Equatable, Sendable {
        case starting
        case recording
        case paused
        case saving
        case error
    }

    let phase: Phase
    var morphsOnHover: Bool = false
    var onHover: ((Bool) -> Void)? = nil
    var onTap: (() -> Void)? = nil

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        let base = ZStack {
            Circle()
                .fill(palette.wellFill.shadow(.inner(color: palette.wellShadow, radius: 0.75, x: 0, y: 1)))
            Circle()
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0), palette.wellRim],
                        startPoint: .center,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.5
                )
            indicatorContent
        }
        .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
        .contentShape(Circle())
        .onTapGesture { onTap?() }
        .overlay {
            if morphsOnHover || onHover != nil {
                AlwaysActiveHoverOverlay { hovering, _ in
                    isHovered = hovering
                    onHover?(hovering)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovered)
        .accessibilityElement()
        .accessibilityLabel(accessibilityText)

        let cursorView = Group {
            if onTap != nil || onHover != nil || morphsOnHover {
                base.clickableCursor()
            } else {
                base
            }
        }

        Group {
            if onTap != nil {
                cursorView.accessibilityAddTraits(.isButton)
            } else {
                cursorView
            }
        }
    }

    @ViewBuilder
    private var indicatorContent: some View {
        switch phase {
        case .starting:
            if reduceMotion {
                Circle()
                    .fill(GlassPillMeetingColors.crimson.opacity(0.78))
                    .frame(width: 7, height: 7)
            } else {
                TimelineView(.animation(minimumInterval: SystemLoadMonitor.shared.level.animationInterval(1.0 / 24.0))) { context in
                    let wave = 0.55 + 0.45 * abs(sin(context.date.timeIntervalSinceReferenceDate * 3.0))
                    Circle()
                        .fill(GlassPillMeetingColors.crimson.opacity(wave))
                        .frame(width: 7.5, height: 7.5)
                }
            }
        case .recording:
            if morphsOnHover && isHovered {
                GlassPillPauseGlyph(color: palette.primary)
                    .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
            } else {
                Circle()
                    .fill(GlassPillMeetingColors.crimson)
                    .frame(width: 8, height: 8)
                    .shadow(color: GlassPillMeetingColors.crimson.opacity(0.45), radius: 3)
            }
        case .paused:
            if morphsOnHover && isHovered {
                Image(systemName: "play.fill")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(GlassPillMeetingColors.crimson)
            } else {
                GlassPillPauseGlyph(color: palette.ink.opacity(0.76))
                    .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
            }
        case .saving:
            if reduceMotion {
                savingDotsCanvas(frame: GlassPillProcessingMark.frame(gather: 1, angle: 0, steady: true))
            } else {
                TimelineView(.animation(minimumInterval: SystemLoadMonitor.shared.level.animationInterval(1.0 / 30.0))) { context in
                    let angle = GlassPillProcessingMark.angle(
                        time: context.date.timeIntervalSinceReferenceDate,
                        reduceMotion: false
                    )
                    savingDotsCanvas(frame: GlassPillProcessingMark.frame(gather: 1, angle: angle, steady: false))
                }
            }
        case .error:
            Image(systemName: "exclamationmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(GlassPillMeetingColors.crimson)
        }
    }

    private func savingDotsCanvas(frame: GlassPillProcessingMark.Frame) -> some View {
        Canvas { graphics, size in
            let mid = CGPoint(x: size.width / 2, y: size.height / 2)
            for dot in frame.dots where dot.opacity > 0.002 {
                let rect = CGRect(
                    x: mid.x + dot.centre.x - dot.radius,
                    y: mid.y + dot.centre.y - dot.radius,
                    width: 2 * dot.radius,
                    height: 2 * dot.radius
                )
                graphics.fill(Path(ellipseIn: rect), with: .color(palette.ink.opacity(dot.opacity)))
            }
        }
        .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
        .accessibilityHidden(true)
    }

    private var accessibilityText: String {
        switch phase {
        case .starting: "Starting meeting recording"
        case .recording: morphsOnHover && isHovered ? "Pause meeting recording" : "Recording meeting"
        case .paused: morphsOnHover && isHovered ? "Resume meeting recording" : "Meeting recording paused"
        case .saving: "Saving meeting recording"
        case .error: "Meeting recording issue"
        }
    }
}

struct MeetingSavedCheckmarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.22, y: rect.minY + rect.height * 0.53))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.43, y: rect.minY + rect.height * 0.74))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.78, y: rect.minY + rect.height * 0.30))
        return path
    }
}

/// Confirmation disc when a meeting finishes: monochrome checkmark with one-shot emerald halo ripple, or neutral mark when no speech was captured.
struct GlassPillMeetingSavedDisc: View {
    var hasCapturedSpeech: Bool = true

    @State private var appeared = false
    @State private var haloExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        let emerald = GlassPillMeetingColors.savedEmerald
        ZStack {
            Circle()
                .fill(palette.wellFill.shadow(.inner(color: palette.wellShadow, radius: 0.75, x: 0, y: 1)))

            Circle()
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0), palette.wellRim],
                        startPoint: .center,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.5
                )

            if hasCapturedSpeech {
                if !reduceMotion {
                    Circle()
                        .stroke(emerald, lineWidth: 1.5)
                        .scaleEffect(haloExpanded ? 1.32 : 0.72)
                        .opacity(haloExpanded ? 0 : 0.55)
                }

                MeetingSavedCheckmarkShape()
                    .trim(from: 0, to: appeared ? 1 : 0)
                    .stroke(
                        palette.ink,
                        style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                    )
                    .frame(width: 11, height: 11)
            } else {
                Image(systemName: "minus")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(palette.detail)
            }
        }
        .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
        .onAppear {
            if reduceMotion || !hasCapturedSpeech {
                appeared = true
                haloExpanded = true
            } else {
                withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) {
                    appeared = true
                }
                withAnimation(.easeOut(duration: 0.55)) {
                    haloExpanded = true
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Leaf view reading `manager.displayedElapsedSeconds` so the router never observes 1 Hz ticks.
struct GlassPillMeetingElapsedLabel: View {
    let manager: MeetingRecorderManager

    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        Text(MeetingIndicatorLabel.elapsed(manager.displayedElapsedSeconds))
            .font(.system(size: 11, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(palette.primary)
            .lineLimit(1)
            .fixedSize()
    }
}

/// Trailing stop control inside the Glass pill while a meeting is active or starting.
struct GlassPillMeetingStopButton: View {
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(isHovered ? palette.fixFillHover : palette.wellFill)
                Circle()
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0), palette.wellRim],
                            startPoint: .center,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.5
                    )
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(palette.ink.opacity(isHovered ? 0.96 : 0.86))
                    .frame(width: 7.5, height: 7.5)
            }
            .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in isHovered = hovering }
        }
        .clickableCursor()
        .accessibilityLabel("Stop meeting recording")
    }
}

/// Right-hand microphone slot during meeting recording; hover opens the mic switcher.
struct GlassPillMeetingMicSlot: View {
    var isWarning = false
    var glyphOpacity: CGFloat = 1
    var onHover: (Bool) -> Void = { _ in }
    var onOpenMenu: () -> Void = {}

    var body: some View {
        GlassPillStateSlot(glyph: .mic, isWarning: isWarning)
            .opacity(glyphOpacity)
            .contentShape(Circle())
            .onTapGesture(perform: onOpenMenu)
            .overlay {
                AlwaysActiveHoverOverlay { hovering, _ in onHover(hovering) }
            }
            .clickableCursor()
            .accessibilityElement()
            .accessibilityLabel("Meeting microphone")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: "Switch microphone", onOpenMenu)
    }
}
