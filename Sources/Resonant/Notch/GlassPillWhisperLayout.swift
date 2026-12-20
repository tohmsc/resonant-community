import AppKit
import SwiftUI

// MARK: - What the drop says, and how big that is

/// Something Resonant learned takes two lines: what kind of thing it was (with
/// where, and its buttons), then what changed. An edit too long to sit side by
/// side puts before over after. Everything else, and an answer, is one row.
///
/// The size never depends on the morph or the pointer, so nothing moves while
/// it is being read and Undo is where it was when you reach for it.
/// Matches `learnContent` in `Windows/assets/indicator.html`; change both together.
extension GlassPillWhisper {
    /// 34 + 21, and 55 + 21.
    static let twoLineHeight: CGFloat = 55
    static let threeLineHeight: CGFloat = 76
    /// A learning's narrowest drop, so a short word still has room for its label and Undo.
    static let minLearningWidth: CGFloat = 176
    static let maxScopeWidth: CGFloat = 89
    static let scopeGap: CGFloat = 4
    static let lineHeight: CGFloat = 18
    static let lineGap: CGFloat = 3
    /// The drop's 13 pt corner less the 5 the buttons sit in from it.
    static let buttonRadius: CGFloat = GlassPillMenuGeometry.cornerRadius - GlassPillMenuGeometry.padding
    /// Both lines of text start here: past the icon.
    static let textIndent: CGFloat = symbolWidth + symbolGap

    static let labelFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    static let scopeFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    static let writtenFont = NSFont.systemFont(ofSize: 12, weight: .semibold)

    /// The kind of thing that was learned. Nil for a message that says it all itself.
    var headline: String? {
        guard whisper.status == nil else { return nil }
        switch whisper.signal {
        case .wordLearned: return whisper.lead == nil ? nil : "Learned word"
        case .editLearned, .formatHabit: return "Learned edit"
        case .wordSuggestion: return "Save word?"
        case .recipientMatch, .voiceprint: return nil
        }
    }

    /// A book for words, a pencil for edits; a tick or a turn back once answered.
    var glyph: String? {
        if let status = whisper.status {
            return status == "Undone" ? "arrow.uturn.backward" : "checkmark"
        }
        switch whisper.signal {
        case .wordLearned, .wordSuggestion: return "character.book.closed"
        case .editLearned, .formatHabit: return "pencil"
        case .recipientMatch, .voiceprint: return whisper.symbol
        }
    }

    var scope: String? {
        guard headline != nil, let name = whisper.surfaceName, !name.isEmpty else { return nil }
        return "in \(name)"
    }

    /// What is written from now on. "Save word?" already asks the question.
    var writtenForm: String {
        guard whisper.signal == .wordSuggestion, whisper.text.hasSuffix("?") else { return whisper.text }
        return String(whisper.text.dropLast())
    }

    /// Every button there is, at rest and under the pointer alike.
    var buttons: [MemoryWhisper.Action] { whisper.actions(hovered: true) }

    /// Before over after: side by side they would not both fit whole.
    var isStacked: Bool {
        headline != nil && whisper.lead != nil && changeWidth > Self.maxWidth
    }

    /// The contents at their natural width, before stepping.
    var naturalWidth: CGFloat {
        if let headline {
            return max(headerWidth(headline), isStacked ? stackedWidth : changeWidth)
        }
        let text = whisper.status ?? whisper.text
        var width = Self.inset + Self.width(text, Self.writtenFont, max: Self.maxTextWidth)
        if glyph != nil { width += Self.textIndent }
        return width + (buttons.isEmpty ? Self.inset : Self.buttonLeadGap + buttonsWidth + Self.buttonTrailingInset)
    }

    /// The drop, hugging its contents in steps of 8.
    var size: CGSize {
        let step = GlassPillMetrics.gap
        let stepped = ((naturalWidth + 1) / step).rounded(.up) * step
        let least = headline == nil ? Self.minWidth : Self.minLearningWidth
        let height = headline == nil ? Self.height : (isStacked ? Self.threeLineHeight : Self.twoLineHeight)
        return CGSize(width: min(Self.maxWidth, max(least, stepped)), height: height)
    }

    /// The whole of it in one sentence, for VoiceOver.
    var spokenSummary: String {
        guard let headline else { return whisper.plainText }
        let place = scope.map { " \($0)" } ?? ""
        return "\(headline)\(place) \(whisper.plainText)"
    }

    static func width(_ text: String, _ font: NSFont, max limit: CGFloat = .greatestFiniteMagnitude) -> CGFloat {
        min(limit, ceil((text as NSString).size(withAttributes: [.font: font]).width))
    }

    private var buttonsWidth: CGFloat {
        buttons.map { Self.buttonWidth($0.label) }.reduce(0, +) + CGFloat(max(0, buttons.count - 1)) * Self.buttonGap
    }

    private func headerWidth(_ headline: String) -> CGFloat {
        var width = Self.inset + Self.textIndent + Self.width(headline, Self.labelFont)
        if let scope { width += Self.scopeGap + Self.width(scope, Self.scopeFont, max: Self.maxScopeWidth) }
        return width + (buttons.isEmpty ? Self.inset : Self.inset + buttonsWidth + GlassPillMenuGeometry.padding)
    }

    private var changeWidth: CGFloat {
        let edges = 2 * Self.inset + Self.textIndent
        let written = Self.width(writtenForm, Self.writtenFont)
        guard let lead = whisper.lead else { return edges + written }
        return edges + Self.width(lead, Self.textFont) + 2 * Self.arrowGap + Self.arrowWidth + written
    }

    private var stackedWidth: CGFloat {
        let lead = Self.width(whisper.lead ?? "", Self.textFont)
        return 2 * Self.inset + Self.textIndent + max(lead, Self.width(writtenForm, Self.writtenFont))
    }
}

// MARK: - The drop's contents

/// The inside of a memory whisper's drop. Monochrome, no badge, no countdown,
/// no close button.
struct GlassPillWhisperRow: View {
    let whisper: GlassPillWhisper
    var onAction: (MemoryWhisper.Action) -> Void = { _ in }

    @Environment(\.glassPillPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The morph and the answer ride the drop's own resize
    /// (`GlassPillMotion.slideAcross`, 0.19 s).
    static let resolveAnimation = Animation.easeOut(duration: 0.19)
    static let calmAnimation = Animation.easeOut(duration: 0.12)

    private var resolve: AnyTransition {
        reduceMotion ? .opacity : .glassPillWhisperResolve
    }

    var body: some View {
        let size = whisper.size
        ZStack {
            if let headline = whisper.headline {
                learning(headline)
                    .transition(resolve)
            } else {
                message
                    .id(whisper.whisper.status)
                    .transition(resolve)
            }
        }
        .frame(width: size.width, height: size.height)
        .animation(reduceMotion ? Self.calmAnimation : Self.resolveAnimation, value: whisper)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(whisper.spokenSummary)
    }

    // MARK: Two lines

    private func learning(_ headline: String) -> some View {
        VStack(alignment: .leading, spacing: GlassPillWhisper.lineGap) {
            HStack(spacing: 0) {
                glyph
                Text(headline)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.primary)
                    .fixedSize()
                if let scope = whisper.scope {
                    Text(scope)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.issueDetail)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, GlassPillWhisper.scopeGap)
                        .layoutPriority(1)
                }
                Spacer(minLength: 0)
                buttonRow
            }
            .frame(height: GlassPillMetrics.disc)
            .padding(.trailing, GlassPillMenuGeometry.padding)

            change
                .padding(.trailing, GlassPillWhisper.inset)
        }
        .padding(.leading, GlassPillWhisper.inset)
        .padding(.top, GlassPillMenuGeometry.padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private var change: some View {
        if whisper.isStacked {
            VStack(alignment: .leading, spacing: GlassPillWhisper.lineGap) {
                before
                after
                    .overlay(alignment: .leading) {
                        // In the icon's column, pointing at the line that replaces the one above.
                        arrow
                            .frame(width: GlassPillWhisper.symbolWidth)
                            .offset(x: -GlassPillWhisper.textIndent)
                    }
            }
            .padding(.leading, GlassPillWhisper.textIndent)
        } else {
            HStack(spacing: 0) {
                if whisper.whisper.lead != nil {
                    before
                    arrow
                        .frame(width: GlassPillWhisper.arrowWidth)
                        .padding(.horizontal, GlassPillWhisper.arrowGap)
                }
                after
            }
            .padding(.leading, GlassPillWhisper.textIndent)
        }
    }

    private var before: some View {
        Text(whisper.whisper.lead ?? "")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(palette.issueDetail)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(height: GlassPillWhisper.lineHeight)
    }

    private var after: some View {
        Text(whisper.writtenForm)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(palette.primary)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(height: GlassPillWhisper.lineHeight)
            .modifier(GlassPillWhisperHeld(isHeld: whisper.showsLeadOnly, reduceMotion: reduceMotion))
    }

    private var arrow: some View {
        Image(systemName: "arrow.right")
            .font(.system(size: 8.5, weight: .bold))
            .foregroundStyle(palette.issueDetail)
            .modifier(GlassPillWhisperHeld(isHeld: whisper.showsLeadOnly, reduceMotion: reduceMotion))
            .accessibilityHidden(true)
    }

    // MARK: One row

    private var message: some View {
        HStack(spacing: 0) {
            glyph
            Text(whisper.whisper.status ?? whisper.whisper.text)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            buttonRow
                .padding(.leading, whisper.buttons.isEmpty ? 0 : GlassPillWhisper.buttonLeadGap)
        }
        .padding(.leading, GlassPillWhisper.inset)
        .padding(.trailing, whisper.buttons.isEmpty ? GlassPillWhisper.inset : GlassPillWhisper.buttonTrailingInset)
    }

    // MARK: Parts

    @ViewBuilder
    private var glyph: some View {
        if let name = whisper.glyph {
            Image(systemName: name)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(palette.symbol)
                .frame(width: GlassPillWhisper.symbolWidth)
                .padding(.trailing, GlassPillWhisper.symbolGap)
                .accessibilityHidden(true)
        }
    }

    private var buttonRow: some View {
        HStack(spacing: GlassPillWhisper.buttonGap) {
            ForEach(whisper.buttons, id: \.self) { action in
                GlassPillWhisperButton(
                    action: action,
                    isLit: whisper.isHovered,
                    spokenLabel: WordLearningPromptCardView.accessibilityLabel(for: action, whisper: whisper.whisper)
                ) { onAction(action) }
            }
        }
        .fixedSize()
    }
}

/// The written form waiting for its beat: there, so nothing moves when it
/// arrives, but not yet seen.
private struct GlassPillWhisperHeld: ViewModifier {
    let isHeld: Bool
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        content
            .blur(radius: isHeld && !reduceMotion ? GlassPillWordsStream.edgeBlur : 0)
            .opacity(isHeld ? 0 : 1)
    }
}

/// Keep is the solid tile. Undo and Skip are an outline until the pointer is
/// on the drop, then fill in.
private struct GlassPillWhisperButton: View {
    let action: MemoryWhisper.Action
    let isLit: Bool
    let spokenLabel: String
    let perform: () -> Void

    @State private var isHovered = false
    @Environment(\.glassPillPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isPrimary: Bool { action == .keep }

    private var fill: Color {
        if isPrimary { return isHovered ? palette.issueTileFillHover : palette.issueTileFill }
        if isHovered { return palette.fixFillHover }
        return isLit ? palette.fixFill : Color.clear
    }

    private var ink: Color {
        if isPrimary { return palette.issueTileText }
        return palette.fixText.opacity(isLit || isHovered ? 1 : 0.76)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: GlassPillWhisper.buttonRadius, style: .continuous)
        Button(action: perform) {
            Text(action.label)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(ink)
                .padding(.horizontal, GlassPillMetrics.gap)
                .frame(height: GlassPillMetrics.disc)
                .background(shape.fill(fill))
                .overlay(shape.strokeBorder(isPrimary ? Color.clear : palette.fixBorder, lineWidth: 0.5))
                // Half the gap to its neighbour, so two buttons never share a point.
                .contentShape(Rectangle().inset(by: -GlassPillWhisper.buttonGap / 2))
        }
        .buttonStyle(GlassPillWhisperButtonStyle(reduceMotion: reduceMotion))
        .fixedSize()
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in isHovered = hovering }
        }
        .clickableCursor()
        .accessibilityLabel(spokenLabel)
    }
}

private struct GlassPillWhisperButtonStyle: ButtonStyle {
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
