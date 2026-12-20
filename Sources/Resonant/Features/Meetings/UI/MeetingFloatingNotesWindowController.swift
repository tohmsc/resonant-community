import AppKit
import CoreText
import Observation
import SwiftUI

struct MeetingFloatingNotesResolvedTitle: Equatable, Sendable {
    let text: String
    let isDateFallback: Bool
}

/// Pure geometry, title resolution, persistence, and level rules for the opt-in floating meeting notes scratchpad.
enum MeetingFloatingNotesWindowPolicy {
    static let defaultSize = CGSize(width: 320, height: 240)
    static let minSize = CGSize(width: 260, height: 180)
    static let edgeMargin: CGFloat = 20
    /// Clears the bottom Glass Pill and Dock cleanly when opened.
    static let bottomClearance: CGFloat = 96
    static let cornerRadius: CGFloat = GlassPillMenuGeometry.cornerRadius
    static let maxTitleLength = 80
    static let savedFrameDefaultsKey = "MeetingFloatingNotesSavedFrame"

    static func defaultFrame(visibleScreen: CGRect, size: CGSize = defaultSize) -> CGRect {
        let clampedWidth = min(max(size.width, minSize.width), max(minSize.width, visibleScreen.width - 32))
        let clampedHeight = min(max(size.height, minSize.height), max(minSize.height, visibleScreen.height - bottomClearance - 24))
        let idealX = visibleScreen.maxX - clampedWidth - edgeMargin
        let x = round(max(visibleScreen.minX, idealX))
        let idealY = visibleScreen.minY + bottomClearance
        let maxY = max(visibleScreen.minY, visibleScreen.maxY - clampedHeight)
        let y = min(max(visibleScreen.minY, idealY), maxY)
        return CGRect(x: x, y: y, width: clampedWidth, height: clampedHeight)
    }

    static func clampedFrame(_ frame: CGRect, visibleScreen: CGRect, minSize: CGSize = minSize) -> CGRect {
        let width = min(max(frame.width, minSize.width), max(minSize.width, visibleScreen.width))
        let height = min(max(frame.height, minSize.height), max(minSize.height, visibleScreen.height))
        let maxX = max(visibleScreen.minX, visibleScreen.maxX - width)
        let maxY = max(visibleScreen.minY, visibleScreen.maxY - height)
        let x = min(max(frame.minX, visibleScreen.minX), maxX)
        let y = min(max(frame.minY, visibleScreen.minY), maxY)
        return CGRect(x: round(x), y: round(y), width: round(width), height: round(height))
    }

    static func windowLevel(isPinned: Bool) -> NSWindow.Level {
        isPinned ? .floating : .normal
    }

    static func encodeFrame(_ rect: CGRect) -> String {
        "\(Int(round(rect.origin.x))),\(Int(round(rect.origin.y))),\(Int(round(rect.size.width))),\(Int(round(rect.size.height)))"
    }

    static func decodeFrame(_ encoded: String?) -> CGRect? {
        guard let encoded else { return nil }
        let parts = encoded
            .split(separator: ",")
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 4,
              parts.allSatisfy(\.isFinite),
              parts[2] > 0,
              parts[3] > 0
        else { return nil }
        return CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }

    static func targetScreenFrame(
        savedFrame: CGRect?,
        screens: [CGRect],
        fallbackScreen: CGRect
    ) -> CGRect {
        guard let savedFrame else { return fallbackScreen }
        let best = screens.max { lhs, rhs in
            let leftArea = area(lhs.intersection(savedFrame))
            let rightArea = area(rhs.intersection(savedFrame))
            return leftArea < rightArea
        }
        if let best, !best.intersection(savedFrame).isEmpty {
            return best
        }
        return fallbackScreen
    }

    static func normalizeEditableTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return nil }
        return String(singleLine.prefix(maxTitleLength))
    }

    static func resolveTitle(
        suggestedTitle: String?,
        calendarTitle: String?,
        startedAt: Date,
        locale: Locale = .current
    ) -> MeetingFloatingNotesResolvedTitle {
        if let suggested = normalizeEditableTitle(suggestedTitle) {
            return MeetingFloatingNotesResolvedTitle(text: suggested, isDateFallback: false)
        }
        if let calendar = normalizeEditableTitle(calendarTitle) {
            return MeetingFloatingNotesResolvedTitle(text: calendar, isDateFallback: false)
        }
        let dateText = startedAt.formatted(
            Date.FormatStyle(locale: locale)
                .weekday(.abbreviated)
                .month(.abbreviated)
                .day()
        )
        return MeetingFloatingNotesResolvedTitle(text: dateText, isDateFallback: true)
    }

    private static func area(_ rect: CGRect) -> CGFloat {
        guard !rect.isNull, !rect.isEmpty else { return 0 }
        return rect.width * rect.height
    }
}

/// Translucent veil policy for the floating meeting notes glass surface.
enum FloatingNotesSurfaceAppearance {
    /// Returns the veil opacity layered over Liquid Glass (macOS 26+) or HUD
    /// material (macOS 14–15), keeping underlying screen content visible at rest
    /// while preserving `GlassPillClearGlass` legibility floors and lifting on focus/hover.
    static func veilOpacity(
        style: GlassPillSurfaceStyle,
        isLight: Bool,
        usesSystemGlass: Bool,
        isFocusedOrHovered: Bool,
        reduceTransparency: Bool = false,
        increasedContrast: Bool = false
    ) -> Double {
        if reduceTransparency { return 1.0 }
        if increasedContrast { return 0.92 }
        if usesSystemGlass {
            switch (style, isLight, isFocusedOrHovered) {
            case (.dark, _, true): return 0.62
            case (.dark, _, false): return 0.46
            case (.clear, true, true): return 0.52
            case (.clear, true, false): return 0.38
            case (.clear, false, true): return 0.56
            case (.clear, false, false): return 0.40
            }
        } else {
            switch (style, isLight, isFocusedOrHovered) {
            case (.dark, _, true): return 0.46
            case (.dark, _, false): return 0.34
            case (.clear, true, true): return 0.52
            case (.clear, true, false): return 0.42
            case (.clear, false, true): return 0.34
            case (.clear, false, false): return 0.22
            }
        }
    }
}

/// Pure UTF-16 Markdown bullet-list editing state machine keeping `liveNotes` as clean `- ` Markdown.
enum FloatingNotesBulletEditor {
    static let maxLevel = 2

    struct BulletLine: Equatable, Sendable {
        /// Line range excluding trailing `\r`/`\n`.
        let lineRange: NSRange
        let level: Int
        let indentLength: Int
        let markerRange: NSRange
        let prefixRange: NSRange
        let contentRange: NSRange
        let isEmptyContent: Bool
    }

    struct Edit: Equatable, Sendable {
        let replaceRange: NSRange
        let replacement: String
        let newSelection: NSRange
    }

    enum TabOutcome: Equatable, Sendable {
        case apply(Edit)
        case swallow
    }

    static func lineContentRanges(in nsText: NSString) -> [NSRange] {
        let total = nsText.length
        guard total > 0 else { return [NSRange(location: 0, length: 0)] }
        var ranges: [NSRange] = []
        var pos = 0
        while pos < total {
            var lineStart = 0
            var lineEnd = 0
            var contentsEnd = 0
            nsText.getLineStart(&lineStart, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: pos, length: 0))
            ranges.append(NSRange(location: lineStart, length: contentsEnd - lineStart))
            if lineEnd <= pos { break }
            pos = lineEnd
        }
        // Trailing newline creates a final empty line.
        let lastChar = nsText.character(at: total - 1)
        if lastChar == 0x0A || lastChar == 0x0D {
            ranges.append(NSRange(location: total, length: 0))
        }
        return ranges
    }

    static func paragraphContentRange(in nsText: NSString, at location: Int) -> NSRange {
        let clamped = min(max(0, location), nsText.length)
        var lineStart = 0
        var lineEnd = 0
        var contentsEnd = 0
        nsText.getLineStart(&lineStart, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: clamped, length: 0))
        return NSRange(location: lineStart, length: contentsEnd - lineStart)
    }

    static func parseBulletLine(in nsText: NSString, lineRange: NSRange) -> BulletLine? {
        guard lineRange.location >= 0, lineRange.upperBound <= nsText.length else { return nil }
        var spaces = 0
        let end = lineRange.upperBound
        while lineRange.location + spaces < end,
              nsText.character(at: lineRange.location + spaces) == 0x20 {
            spaces += 1
        }
        guard spaces % 2 == 0 else { return nil }
        let level = spaces / 2
        guard level <= maxLevel else { return nil }
        let markerStart = lineRange.location + spaces
        guard markerStart + 1 < end else { return nil }
        guard nsText.character(at: markerStart) == 0x2D, // '-'
              nsText.character(at: markerStart + 1) == 0x20 else {
            return nil
        }
        let prefixLength = spaces + 2
        let prefixRange = NSRange(location: lineRange.location, length: prefixLength)
        let contentStart = lineRange.location + prefixLength
        let contentRange = NSRange(location: contentStart, length: max(0, end - contentStart))
        let content = nsText.substring(with: contentRange)
        let isEmptyContent = content.trimmingCharacters(in: .whitespaces).isEmpty
        return BulletLine(
            lineRange: lineRange,
            level: level,
            indentLength: spaces,
            markerRange: NSRange(location: markerStart, length: 1),
            prefixRange: prefixRange,
            contentRange: contentRange,
            isEmptyContent: isEmptyContent
        )
    }

    static func editForSpaceAfterStar(in text: String, selection: NSRange) -> Edit? {
        guard selection.length == 0 else { return nil }
        let nsText = text as NSString
        guard selection.location <= nsText.length else { return nil }
        let lineRange = paragraphContentRange(in: nsText, at: selection.location)
        var spaces = 0
        while lineRange.location + spaces < selection.location,
              nsText.character(at: lineRange.location + spaces) == 0x20 {
            spaces += 1
        }
        guard spaces % 2 == 0, spaces / 2 <= maxLevel else { return nil }
        let starPos = lineRange.location + spaces
        guard selection.location == starPos + 1,
              starPos < nsText.length,
              nsText.character(at: starPos) == 0x2A else { // '*'
            return nil
        }
        return Edit(
            replaceRange: NSRange(location: starPos, length: 1),
            replacement: "- ",
            newSelection: NSRange(location: starPos + 2, length: 0)
        )
    }

    static func editForReturn(in text: String, selection: NSRange) -> Edit? {
        let nsText = text as NSString
        guard selection.location <= nsText.length, selection.upperBound <= nsText.length else { return nil }
        let lineRange = paragraphContentRange(in: nsText, at: selection.location)
        guard let bullet = parseBulletLine(in: nsText, lineRange: lineRange) else { return nil }

        // Caret before `- ` lets AppKit insert a blank line above cleanly.
        guard selection.location >= bullet.prefixRange.upperBound else { return nil }

        if selection.length == 0, bullet.isEmptyContent {
            if bullet.level > 0 {
                let newIndent = String(repeating: " ", count: (bullet.level - 1) * 2)
                let replacement = newIndent + "- "
                return Edit(
                    replaceRange: bullet.prefixRange,
                    replacement: replacement,
                    newSelection: NSRange(location: bullet.lineRange.location + (replacement as NSString).length, length: 0)
                )
            }
            return Edit(
                replaceRange: bullet.prefixRange,
                replacement: "",
                newSelection: NSRange(location: bullet.lineRange.location, length: 0)
            )
        }

        let endLineRange = paragraphContentRange(in: nsText, at: selection.upperBound)
        // If selection ends on a non-bullet line, keep bullet prefix of starting line.
        _ = endLineRange
        let indent = String(repeating: " ", count: bullet.indentLength)
        let inserted = "\n" + indent + "- "
        return Edit(
            replaceRange: selection,
            replacement: inserted,
            newSelection: NSRange(location: selection.location + (inserted as NSString).length, length: 0)
        )
    }

    static func editForBackspace(in text: String, selection: NSRange) -> Edit? {
        guard selection.length == 0 else { return nil }
        let nsText = text as NSString
        guard selection.location <= nsText.length else { return nil }
        let lineRange = paragraphContentRange(in: nsText, at: selection.location)
        guard let bullet = parseBulletLine(in: nsText, lineRange: lineRange) else { return nil }
        guard selection.location > bullet.lineRange.location,
              selection.location <= bullet.prefixRange.upperBound else {
            return nil
        }

        if bullet.level > 0 {
            let replacement = String(repeating: " ", count: (bullet.level - 1) * 2) + "- "
            return Edit(
                replaceRange: bullet.prefixRange,
                replacement: replacement,
                newSelection: NSRange(location: bullet.lineRange.location + (replacement as NSString).length, length: 0)
            )
        }
        return Edit(
            replaceRange: bullet.prefixRange,
            replacement: "",
            newSelection: NSRange(location: bullet.lineRange.location, length: 0)
        )
    }

    static func selectedLineRangeIndices(in nsText: NSString, selection: NSRange) -> (lines: [NSRange], firstIndex: Int, lastIndex: Int) {
        let allLines = lineContentRanges(in: nsText)
        guard !allLines.isEmpty else { return ([], 0, 0) }
        let startLoc = min(max(0, selection.location), nsText.length)
        let endLoc: Int
        if selection.length > 0 {
            let candidateEnd = max(startLoc, selection.upperBound - 1)
            endLoc = min(candidateEnd, nsText.length)
        } else {
            endLoc = startLoc
        }

        var firstIndex = allLines.count - 1
        var lastIndex = 0
        for (idx, line) in allLines.enumerated() {
            // Check using full line (including newline) for line containment.
            let lineEndIncludingNewline = (idx + 1 < allLines.count) ? allLines[idx + 1].location : nsText.length
            if startLoc >= line.location && startLoc <= lineEndIncludingNewline {
                if startLoc < lineEndIncludingNewline || idx == allLines.count - 1 || lineEndIncludingNewline == line.upperBound {
                    firstIndex = min(firstIndex, idx)
                } else if startLoc == line.location {
                    firstIndex = min(firstIndex, idx)
                }
            }
            if endLoc >= line.location && endLoc <= lineEndIncludingNewline {
                if endLoc < lineEndIncludingNewline || idx == allLines.count - 1 || lineEndIncludingNewline == line.upperBound {
                    lastIndex = max(lastIndex, idx)
                } else if endLoc == line.location {
                    lastIndex = max(lastIndex, idx)
                }
            }
        }
        if lastIndex < firstIndex {
            lastIndex = firstIndex
        }
        return (allLines, firstIndex, lastIndex)
    }

    static func editForTab(in text: String, selection: NSRange, isBacktab: Bool) -> TabOutcome {
        let nsText = text as NSString
        let (allLines, firstIndex, lastIndex) = selectedLineRangeIndices(in: nsText, selection: selection)
        let selectedLines = Array(allLines[firstIndex...lastIndex])
        let parsedSelected = selectedLines.map { parseBulletLine(in: nsText, lineRange: $0) }
        guard parsedSelected.contains(where: { $0 != nil }) else {
            return .swallow
        }

        var prevEffectiveLevel: Int?
        if firstIndex > 0 {
            prevEffectiveLevel = parseBulletLine(in: nsText, lineRange: allLines[firstIndex - 1])?.level
        }

        let spanStart = selectedLines.first?.location ?? 0
        let spanEnd = selectedLines.last?.upperBound ?? spanStart
        let spanRange = NSRange(location: spanStart, length: spanEnd - spanStart)

        var newSegment = ""
        var startDelta = 0
        var endDelta = 0
        let selStart = selection.location
        let selEnd = selection.upperBound

        for (offset, lineRange) in selectedLines.enumerated() {
            let lineString = nsText.substring(with: lineRange)
            if offset > 0 {
                newSegment += "\n"
            }
            guard let bullet = parsedSelected[offset] else {
                newSegment += lineString
                prevEffectiveLevel = nil
                continue
            }

            let desiredLevel: Int
            if isBacktab {
                desiredLevel = max(0, bullet.level - 1)
            } else {
                let maxAllowed = min(maxLevel, (prevEffectiveLevel ?? -1) + 1)
                desiredLevel = min(bullet.level + 1, maxAllowed)
            }
            prevEffectiveLevel = desiredLevel

            let delta = (desiredLevel - bullet.level) * 2
            if delta > 0 {
                let prefix = String(repeating: " ", count: delta)
                newSegment += prefix + lineString
            } else if delta < 0 {
                let drop = min(-delta, (lineString as NSString).length)
                newSegment += (lineString as NSString).substring(from: drop)
            } else {
                newSegment += lineString
            }

            if delta != 0 {
                if offset == 0 && selStart >= bullet.lineRange.location {
                    if delta < 0 && selStart < bullet.lineRange.location - delta {
                        startDelta += bullet.lineRange.location - selStart
                    } else {
                        startDelta += delta
                    }
                } else if selStart > lineRange.location {
                    startDelta += delta
                }

                if selEnd >= bullet.lineRange.location {
                    if delta < 0 && selEnd < bullet.lineRange.location - delta {
                        endDelta += bullet.lineRange.location - selEnd
                    } else {
                        endDelta += delta
                    }
                }
            }
        }

        if spanRange.length == (newSegment as NSString).length && nsText.substring(with: spanRange) == newSegment {
            return .swallow
        }

        let newStart = max(spanStart, selStart + startDelta)
        let newEnd = max(newStart, selEnd + endDelta)
        return .apply(
            Edit(
                replaceRange: spanRange,
                replacement: newSegment,
                newSelection: NSRange(location: newStart, length: selection.length == 0 ? 0 : newEnd - newStart)
            )
        )
    }

    static func editForToggleBullets(in text: String, selection: NSRange) -> Edit {
        let nsText = text as NSString
        let (allLines, firstIndex, lastIndex) = selectedLineRangeIndices(in: nsText, selection: selection)
        let selectedLines = Array(allLines[firstIndex...lastIndex])
        let singleLine = selectedLines.count == 1

        let targetFlags = selectedLines.map { line -> Bool in
            if singleLine { return true }
            let trimmed = nsText.substring(with: line).trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty
        }

        let parsed = selectedLines.map { parseBulletLine(in: nsText, lineRange: $0) }
        var allTargetsAreBullets = true
        for (idx, isTarget) in targetFlags.enumerated() where isTarget {
            if parsed[idx] == nil {
                allTargetsAreBullets = false
                break
            }
        }

        let spanStart = selectedLines.first?.location ?? 0
        let spanEnd = selectedLines.last?.upperBound ?? spanStart
        let spanRange = NSRange(location: spanStart, length: spanEnd - spanStart)

        var newSegment = ""
        var startDelta = 0
        var endDelta = 0
        let selStart = selection.location
        let selEnd = selection.upperBound

        for (offset, lineRange) in selectedLines.enumerated() {
            let lineString = nsText.substring(with: lineRange)
            if offset > 0 {
                newSegment += "\n"
            }
            guard targetFlags[offset] else {
                newSegment += lineString
                continue
            }

            if allTargetsAreBullets, let bullet = parsed[offset] {
                let drop = bullet.prefixRange.length
                let stripped = (lineString as NSString).substring(from: drop)
                newSegment += stripped
                let delta = -drop
                if selStart >= lineRange.location {
                    if selStart < lineRange.location + drop {
                        startDelta += lineRange.location - selStart
                    } else {
                        startDelta += delta
                    }
                }
                if selEnd >= lineRange.location {
                    if selEnd < lineRange.location + drop {
                        endDelta += lineRange.location - selEnd
                    } else {
                        endDelta += delta
                    }
                }
            } else if parsed[offset] == nil {
                let added = "- "
                newSegment += added + lineString
                let delta = 2
                if selStart >= lineRange.location {
                    startDelta += delta
                }
                if selEnd >= lineRange.location {
                    endDelta += delta
                }
            } else {
                newSegment += lineString
            }
        }

        let newStart = max(spanStart, selStart + startDelta)
        let newEnd = max(newStart, selEnd + endDelta)
        return Edit(
            replaceRange: spanRange,
            replacement: newSegment,
            newSelection: NSRange(location: newStart, length: selection.length == 0 ? 0 : newEnd - newStart)
        )
    }

    static func normalizePastedPlainText(_ raw: String) -> String {
        let normalizedLineEndings = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalizedLineEndings.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.map { subLine -> String in
            let line = String(subLine)
            var indentSpaces = 0
            var index = line.startIndex
            while index < line.endIndex {
                let ch = line[index]
                if ch == " " {
                    indentSpaces += 1
                    index = line.index(after: index)
                } else if ch == "\t" {
                    indentSpaces += 2
                    index = line.index(after: index)
                } else {
                    break
                }
            }

            let remainder = String(line[index...])
            let markerPrefixes = ["- ", "* ", "• ", "– ", "— "]
            for prefix in markerPrefixes where remainder.hasPrefix(prefix) {
                let level = min(maxLevel, indentSpaces / 2)
                let indent = String(repeating: " ", count: level * 2)
                let body = remainder.dropFirst(prefix.count)
                    .replacingOccurrences(of: "\t", with: "  ")
                return indent + "- " + body
            }

            // Preserve spacing on non-bullet lines, normalizing tabs to 2 spaces.
            return line.replacingOccurrences(of: "\t", with: "  ")
        }.joined(separator: "\n")
    }
}

private extension NSAttributedString.Key {
    static let floatingNotesBulletMarker = NSAttributedString.Key("ResonantFloatingNotesBulletMarker")
}

private extension GlassPillPalette {
    var nsInkColor: NSColor {
        switch kind {
        case .clearLight:
            return NSColor(calibratedRed: 20.0 / 255.0, green: 19.0 / 255.0, blue: 18.0 / 255.0, alpha: 1.0)
        case .darkHud, .clearDark:
            return NSColor(white: 1.0, alpha: 1.0)
        }
    }

    var nsPrimaryColor: NSColor {
        switch kind {
        case .clearLight:
            return nsInkColor.withAlphaComponent(0.92)
        case .clearDark:
            return nsInkColor.withAlphaComponent(0.96)
        case .darkHud:
            return nsInkColor.withAlphaComponent(0.92)
        }
    }

    var nsDetailColor: NSColor {
        switch kind {
        case .clearLight:
            return nsInkColor.withAlphaComponent(0.52)
        case .clearDark:
            return nsInkColor.withAlphaComponent(0.55)
        case .darkHud:
            return nsInkColor.withAlphaComponent(0.50)
        }
    }

    var nsHintColor: NSColor {
        switch kind {
        case .clearLight:
            return nsInkColor.withAlphaComponent(0.52)
        case .clearDark:
            return nsInkColor.withAlphaComponent(0.55)
        case .darkHud:
            return nsInkColor.withAlphaComponent(0.62)
        }
    }

    var nsRowHoverColor: NSColor {
        switch kind {
        case .clearLight:
            return nsInkColor.withAlphaComponent(0.075)
        case .clearDark:
            return nsInkColor.withAlphaComponent(0.14)
        case .darkHud:
            return nsInkColor.withAlphaComponent(0.12)
        }
    }

    var nsBulletMarkerColor: NSColor {
        nsInkColor.withAlphaComponent(0.42)
    }

    var nsSelectionColor: NSColor {
        switch kind {
        case .clearLight:
            return NSColor.black.withAlphaComponent(0.14)
        case .darkHud, .clearDark:
            return NSColor.white.withAlphaComponent(0.20)
        }
    }
}

private final class FloatingMeetingNotesPanel: NSPanel {
    var onRequestHide: (() -> Void)?
    var onFlagMoment: (() -> Void)?
    var onOpenInResonant: (() -> Void)?
    var onToggleBullets: (() -> Void)?
    weak var notesTextView: FloatingNotesInnerTextView?
    weak var titleEditField: NSTextField?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onRequestHide?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown {
            let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if mods == .command {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "w":
                    onRequestHide?()
                    return true
                case "d":
                    onFlagMoment?()
                    return true
                case "o":
                    onOpenInResonant?()
                    return true
                default:
                    break
                }
            } else if mods == [.command, .shift], event.keyCode == 28 {
                let isEditingTitle = titleEditField?.currentEditor() != nil
                    && firstResponder === titleEditField?.currentEditor()
                if !isEditingTitle {
                    onToggleBullets?()
                    return true
                }
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Raycast Notes-style lightweight floating scratchpad shown on demand (or when
/// `meetingAutoOpenFloatingNotes` is enabled). Minimizing or closing folds back
/// into the bottom Glass Pill without interrupting the active call recording.
@MainActor
@Observable
final class MeetingFloatingNotesWindowController: NSObject, NSWindowDelegate {
    private(set) var isVisible = false
    private(set) var isWindowKey = false
    var isPinned = true {
        didSet {
            panel?.level = MeetingFloatingNotesWindowPolicy.windowLevel(isPinned: isPinned)
        }
    }

    var isOccluded: Bool {
        guard let panel, isVisible else { return false }
        return !panel.occlusionState.contains(.visible)
    }

    @ObservationIgnored private var panel: FloatingMeetingNotesPanel?
    @ObservationIgnored private var savedFrame: CGRect?
    @ObservationIgnored private var animationGeneration: UInt64 = 0
    @ObservationIgnored private var framePersistTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSavedFrame: CGRect?

    override init() {
        self.savedFrame = MeetingFloatingNotesWindowPolicy.decodeFrame(
            UserDefaults.standard.string(forKey: MeetingFloatingNotesWindowPolicy.savedFrameDefaultsKey)
        )
        super.init()
    }

    func show(appState: AppState, manager: MeetingRecorderManager, activate: Bool = true) {
        animationGeneration &+= 1
        let panel = ensurePanel(appState: appState, manager: manager)
        let fallbackScreen = (BottomDictationPillController.resolveTargetScreen(
            pinnedDisplayId: appState.settingsManager.pinnedDisplayId
        ) ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let visibleScreen = MeetingFloatingNotesWindowPolicy.targetScreenFrame(
            savedFrame: savedFrame,
            screens: NSScreen.screens.map(\.visibleFrame),
            fallbackScreen: fallbackScreen
        )
        let targetFrame = savedFrame.map {
            MeetingFloatingNotesWindowPolicy.clampedFrame($0, visibleScreen: visibleScreen)
        } ?? MeetingFloatingNotesWindowPolicy.defaultFrame(visibleScreen: visibleScreen)

        panel.level = MeetingFloatingNotesWindowPolicy.windowLevel(isPinned: isPinned)

        let shouldAnimateIn = !isVisible || !panel.isVisible
        if shouldAnimateIn && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            var startFrame = targetFrame
            startFrame.origin.y -= 8
            panel.setFrame(startFrame, display: false)
            panel.alphaValue = 0
            orderPanel(panel, activate: activate)
            isWindowKey = panel.isKeyWindow
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
                panel.animator().setFrame(targetFrame, display: true)
            }
        } else {
            panel.setFrame(targetFrame, display: true)
            panel.alphaValue = 1
            orderPanel(panel, activate: activate)
            isWindowKey = panel.isKeyWindow
        }
        isVisible = true
    }

    func hide(animated: Bool = true) {
        FloatingTooltipPresenter.shared.hideAll()
        animationGeneration &+= 1
        let gen = animationGeneration
        guard let panel else {
            isVisible = false
            isWindowKey = false
            return
        }
        persistSavedFrame(panel.frame, immediate: true)
        isVisible = false

        guard animated, panel.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            panel.alphaValue = 1
            panel.orderOut(nil)
            isWindowKey = false
            return
        }

        let restingFrame = panel.frame
        var endFrame = restingFrame
        endFrame.origin.y -= 8
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.13
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
            panel.animator().setFrame(endFrame, display: true)
        } completionHandler: { [weak self, weak panel] in
            Task { @MainActor in
                guard let self, self.animationGeneration == gen else { return }
                panel?.orderOut(nil)
                self.isWindowKey = false
                panel?.alphaValue = 1
                panel?.setFrame(restingFrame, display: false)
            }
        }
    }

    func closeAndReset(animated: Bool = true) {
        FloatingTooltipPresenter.shared.hideAll()
        animationGeneration &+= 1
        let gen = animationGeneration
        guard let panel else {
            isVisible = false
            isWindowKey = false
            return
        }
        persistSavedFrame(panel.frame, immediate: true)
        isVisible = false
        isWindowKey = false

        guard animated, panel.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            panel.delegate = nil
            panel.orderOut(nil)
            panel.close()
            self.panel = nil
            return
        }

        var endFrame = panel.frame
        endFrame.origin.y -= 8
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.13
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
            panel.animator().setFrame(endFrame, display: true)
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.animationGeneration == gen else { return }
                self.panel?.delegate = nil
                self.panel?.orderOut(nil)
                self.panel?.close()
                self.panel = nil
            }
        }
    }

    func windowDidMove(_ notification: Notification) {
        if let panel, isVisible {
            persistSavedFrame(panel.frame)
        }
    }

    func windowDidResize(_ notification: Notification) {
        if let panel, isVisible {
            persistSavedFrame(panel.frame)
        }
    }

    func windowWillClose(_ notification: Notification) {
        flushSavedFrame()
        isVisible = false
        isWindowKey = false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        isWindowKey = true
    }

    func windowDidResignKey(_ notification: Notification) {
        isWindowKey = false
    }

    private func orderPanel(_ panel: NSPanel, activate: Bool) {
        if activate {
            panel.makeKeyAndOrderFront(nil)
        } else {
            IndicatorOverlayWindowSupport.beforeOverlayPresentation?()
            panel.orderFrontRegardless()
        }
    }

    private func persistSavedFrame(_ frame: CGRect, immediate: Bool = false) {
        savedFrame = frame
        if immediate {
            pendingSavedFrame = frame
            flushSavedFrame()
            return
        }
        pendingSavedFrame = frame
        framePersistTask?.cancel()
        framePersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.flushSavedFrame()
        }
    }

    private func flushSavedFrame() {
        framePersistTask?.cancel()
        framePersistTask = nil
        guard let frame = pendingSavedFrame else { return }
        pendingSavedFrame = nil
        UserDefaults.standard.set(
            MeetingFloatingNotesWindowPolicy.encodeFrame(frame),
            forKey: MeetingFloatingNotesWindowPolicy.savedFrameDefaultsKey
        )
    }

    private func ensurePanel(appState: AppState, manager: MeetingRecorderManager) -> FloatingMeetingNotesPanel {
        let rootView = MeetingFloatingNotesView(
            appState: appState,
            manager: manager,
            controller: self
        )
        if let existing = panel {
            if let hosting = existing.contentView as? NSHostingView<MeetingFloatingNotesView> {
                hosting.rootView = rootView
            } else {
                existing.contentView = NSHostingView(rootView: rootView)
            }
            return existing
        }

        let created = FloatingMeetingNotesPanel(
            contentRect: NSRect(origin: .zero, size: MeetingFloatingNotesWindowPolicy.defaultSize),
            styleMask: [.borderless, .nonactivatingPanel, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        created.isFloatingPanel = true
        created.becomesKeyOnlyIfNeeded = true
        created.level = MeetingFloatingNotesWindowPolicy.windowLevel(isPinned: isPinned)
        created.backgroundColor = .clear
        created.isOpaque = false
        created.hasShadow = true
        created.isMovableByWindowBackground = true
        created.hidesOnDeactivate = false
        created.tabbingMode = .disallowed
        created.sharingType = .none
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .canJoinAllApplications]
        created.minSize = MeetingFloatingNotesWindowPolicy.minSize
        created.delegate = self
        created.onRequestHide = { [weak self] in
            self?.hide()
        }
        created.contentView = NSHostingView(rootView: rootView)
        panel = created
        return created
    }
}

@MainActor
private struct FloatingNotesMenuActions {
    var canFlag: Bool
    var showsFlag: Bool
    var isPinned: Bool
    var isBulletAtSelection: Bool
    var onToggleBullets: () -> Void
    var onFlagMoment: () -> Void
    var onTogglePin: () -> Void
    var onOpenInResonant: () -> Void
}

@MainActor
private final class FloatingNotesMenuHandler: NSObject {
    var actions: FloatingNotesMenuActions

    init(actions: FloatingNotesMenuActions) {
        self.actions = actions
    }

    @objc func toggleBullets(_ sender: Any?) {
        actions.onToggleBullets()
    }

    @objc func flagMoment(_ sender: Any?) {
        actions.onFlagMoment()
    }

    @objc func togglePin(_ sender: Any?) {
        actions.onTogglePin()
    }

    @objc func openInResonant(_ sender: Any?) {
        actions.onOpenInResonant()
    }

    func buildMenu(textView: NSTextView?) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let bulletsItem = NSMenuItem(
            title: "Bulleted List",
            action: #selector(toggleBullets(_:)),
            keyEquivalent: "8"
        )
        bulletsItem.keyEquivalentModifierMask = [.command, .shift]
        bulletsItem.target = self
        bulletsItem.state = actions.isBulletAtSelection ? .on : .off
        bulletsItem.isEnabled = true
        menu.addItem(bulletsItem)

        if actions.showsFlag {
            let flagItem = NSMenuItem(
                title: "Flag This Moment",
                action: #selector(flagMoment(_:)),
                keyEquivalent: "d"
            )
            flagItem.keyEquivalentModifierMask = [.command]
            flagItem.target = self
            flagItem.isEnabled = actions.canFlag
            menu.addItem(flagItem)
        }

        if let textView {
            menu.addItem(.separator())
            let hasSelection = textView.selectedRange().length > 0

            let cutItem = NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
            cutItem.keyEquivalentModifierMask = [.command]
            cutItem.target = textView
            cutItem.isEnabled = hasSelection
            menu.addItem(cutItem)

            let copyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
            copyItem.keyEquivalentModifierMask = [.command]
            copyItem.target = textView
            copyItem.isEnabled = hasSelection
            menu.addItem(copyItem)

            let pasteItem = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
            pasteItem.keyEquivalentModifierMask = [.command]
            pasteItem.target = textView
            pasteItem.isEnabled = NSPasteboard.general.string(forType: .string) != nil
            menu.addItem(pasteItem)
        }

        menu.addItem(.separator())

        let pinItem = NSMenuItem(
            title: "Float on Top",
            action: #selector(togglePin(_:)),
            keyEquivalent: ""
        )
        pinItem.target = self
        pinItem.state = actions.isPinned ? .on : .off
        pinItem.isEnabled = true
        menu.addItem(pinItem)

        let openItem = NSMenuItem(
            title: "Open in Resonant",
            action: #selector(openInResonant(_:)),
            keyEquivalent: "o"
        )
        openItem.keyEquivalentModifierMask = [.command]
        openItem.target = self
        openItem.isEnabled = true
        menu.addItem(openItem)

        return menu
    }
}

private final class FloatingNotesDragHostView: NSView {
    var menuHandler: FloatingNotesMenuHandler?

    override var mouseDownCanMoveWindow: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func menu(for event: NSEvent) -> NSMenu? {
        menuHandler?.buildMenu(textView: nil)
    }
}

private struct FloatingNotesDragArea: NSViewRepresentable {
    var menuHandler: FloatingNotesMenuHandler

    func makeNSView(context: Context) -> FloatingNotesDragHostView {
        let view = FloatingNotesDragHostView()
        view.menuHandler = menuHandler
        return view
    }

    func updateNSView(_ nsView: FloatingNotesDragHostView, context: Context) {
        nsView.menuHandler = menuHandler
    }
}

private final class FloatingNotesTitleNSView: NSView, NSTextFieldDelegate {
    var resolvedTitle: MeetingFloatingNotesResolvedTitle = .init(text: "", isDateFallback: true) {
        didSet {
            if !isEditing {
                needsDisplay = true
                invalidateHoverRect()
            }
        }
    }
    var palette: GlassPillPalette = .darkHud {
        didSet {
            if oldValue.kind != palette.kind {
                needsDisplay = true
                if isEditing {
                    applyFieldAppearance()
                }
            }
        }
    }
    var menuHandler: FloatingNotesMenuHandler?
    var onCommitTitle: ((String?) -> Void)?

    private let textField = NSTextField()
    private var isEditing = false
    private var isHovered = false
    private var isFinishingExplicitly = false
    private var trackingArea: NSTrackingArea?
    private let tooltipToken = UUID()

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        textField.isBordered = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.isHidden = true
        textField.maximumNumberOfLines = 1
        textField.cell?.usesSingleLineMode = true
        textField.cell?.isScrollable = true
        textField.delegate = self
        addSubview(textField)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let panel = window as? FloatingMeetingNotesPanel {
            panel.titleEditField = textField
        }
        if window == nil {
            isHovered = false
            FloatingTooltipPresenter.shared.hide(token: tooltipToken)
        }
    }

    override func layout() {
        super.layout()
        let font = displayFont
        let lineHeight = ceil(font.ascender - font.descender + 2)
        let y = floor((bounds.height - lineHeight) * 0.5)
        textField.frame = NSRect(x: -2, y: y, width: max(20, bounds.width + 2), height: lineHeight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let rect = isEditing ? .zero : glyphPillRect
        let area = NSTrackingArea(
            rect: rect,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        if !isEditing {
            addCursorRect(glyphPillRect, cursor: .arrow)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        updateHoverState(atWindowPoint: event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHoverState(atWindowPoint: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(false)
    }

    private func updateHoverState(atWindowPoint point: NSPoint) {
        guard !isEditing else {
            setHovered(false)
            return
        }
        let local = convert(point, from: nil)
        setHovered(glyphPillRect.contains(local))
    }

    private func setHovered(_ hovering: Bool) {
        guard isHovered != hovering else { return }
        isHovered = hovering
        needsDisplay = true
        if hovering, let window {
            let screenRect = window.convertToScreen(convert(glyphPillRect, to: nil))
            if !screenRect.isEmpty {
                FloatingTooltipPresenter.shared.show(
                    title: "Rename",
                    subtitle: nil,
                    isFallback: false,
                    anchorScreenRect: screenRect,
                    preferredEdge: .above,
                    token: tooltipToken
                )
            }
        } else {
            FloatingTooltipPresenter.shared.hide(token: tooltipToken)
        }
    }

    private func invalidateHoverRect() {
        updateTrackingAreas()
        window?.invalidateCursorRects(for: self)
    }

    private var displayFont: NSFont {
        NSFont.systemFont(
            ofSize: 13,
            weight: (resolvedTitle.isDateFallback && !isEditing) ? .medium : .semibold
        )
    }

    private var glyphRunRect: NSRect {
        let attributes = displayAttributes
        let measured = (resolvedTitle.text as NSString).size(withAttributes: attributes)
        let width = min(bounds.width, ceil(measured.width))
        let height: CGFloat = 16
        let y = floor((bounds.height - height) * 0.5)
        return NSRect(x: 0, y: y, width: max(24, width), height: height)
    }

    private var glyphPillRect: NSRect {
        let pill = glyphRunRect.insetBy(dx: -4, dy: -2)
        let maxX = bounds.width + 4
        let minX = max(-4, pill.minX)
        return NSRect(
            x: minX,
            y: max(0, pill.minY),
            width: min(pill.width, maxX - minX),
            height: min(pill.height, bounds.height)
        )
    }

    private var displayAttributes: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let color = resolvedTitle.isDateFallback ? palette.nsDetailColor : palette.nsPrimaryColor
        return [
            .font: displayFont,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !isEditing else { return }

        if isHovered {
            let path = NSBezierPath(roundedRect: glyphPillRect, xRadius: 5, yRadius: 5)
            palette.nsRowHoverColor.setFill()
            path.fill()
        }

        let font = displayFont
        let textHeight = ceil(font.ascender - font.descender)
        let textRect = NSRect(
            x: 0,
            y: floor((bounds.height - textHeight) * 0.5),
            width: bounds.width,
            height: textHeight + 2
        )
        (resolvedTitle.text as NSString).draw(
            with: textRect,
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine],
            attributes: displayAttributes
        )
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if isEditing {
            return super.hitTest(point)
        }
        // Clicking anywhere else in the 34pt band falls through to FloatingNotesDragArea.
        return glyphPillRect.contains(local) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard !isEditing else {
            super.mouseDown(with: event)
            return
        }
        if event.type == .rightMouseDown || event.modifierFlags.contains(.control) {
            return
        }
        guard let window else { return }
        let startPoint = event.locationInWindow
        var dragStarted = false
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseDragged {
                let dx = next.locationInWindow.x - startPoint.x
                let dy = next.locationInWindow.y - startPoint.y
                if hypot(dx, dy) >= 3.0 {
                    dragStarted = true
                    setHovered(false)
                    window.performDrag(with: event)
                    break
                }
            } else if next.type == .leftMouseUp {
                break
            }
        }
        if !dragStarted {
            beginEditing()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        menuHandler?.buildMenu(textView: nil)
    }

    private func applyFieldAppearance() {
        let editFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
        textField.font = editFont
        textField.textColor = palette.nsPrimaryColor
        if let fieldEditor = textField.currentEditor() as? NSTextView {
            fieldEditor.insertionPointColor = palette.nsPrimaryColor
            fieldEditor.selectedTextAttributes = [.backgroundColor: palette.nsSelectionColor]
        }
        textField.placeholderAttributedString = NSAttributedString(
            string: resolvedTitle.text,
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: palette.nsHintColor,
            ]
        )
    }

    func beginEditing() {
        guard !isEditing, let window else { return }
        setHovered(false)
        isEditing = true
        isFinishingExplicitly = false
        applyFieldAppearance()
        textField.stringValue = resolvedTitle.isDateFallback ? "" : resolvedTitle.text
        textField.isHidden = false
        needsLayout = true
        layoutSubtreeIfNeeded()
        needsDisplay = true
        invalidateHoverRect()

        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(textField)
        if !textField.stringValue.isEmpty, let editor = textField.currentEditor() as? NSTextView {
            editor.selectAll(nil)
            editor.insertionPointColor = palette.nsPrimaryColor
            editor.selectedTextAttributes = [.backgroundColor: palette.nsSelectionColor]
        }
    }

    private func finishEditing(commit: Bool, restoreFocusToNotes: Bool) {
        guard isEditing else { return }
        isFinishingExplicitly = true
        isEditing = false
        let rawValue = textField.stringValue
        textField.isHidden = true
        needsDisplay = true
        invalidateHoverRect()

        if commit {
            onCommitTitle?(MeetingFloatingNotesWindowPolicy.normalizeEditableTitle(rawValue))
        }

        if restoreFocusToNotes,
           let panel = window as? FloatingMeetingNotesPanel,
           let notes = panel.notesTextView {
            panel.makeFirstResponder(notes)
        } else if window?.firstResponder === textField || window?.firstResponder === textField.currentEditor() {
            window?.makeFirstResponder(nil)
        }
        isFinishingExplicitly = false
    }

    func controlTextDidChange(_ obj: Notification) {
        let raw = textField.stringValue
        let noNewlines = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        let clamped = noNewlines.count > MeetingFloatingNotesWindowPolicy.maxTitleLength
            ? String(noNewlines.prefix(MeetingFloatingNotesWindowPolicy.maxTitleLength))
            : noNewlines
        if clamped != raw {
            let range = textField.currentEditor()?.selectedRange
            textField.stringValue = clamped
            if let range, let editor = textField.currentEditor() {
                let len = (clamped as NSString).length
                editor.selectedRange = NSRange(location: min(range.location, len), length: 0)
            }
        }
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            finishEditing(commit: false, restoreFocusToNotes: true)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:))
            || commandSelector == #selector(NSResponder.insertTab(_:)) {
            finishEditing(commit: true, restoreFocusToNotes: true)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard isEditing, !isFinishingExplicitly else { return }
        finishEditing(commit: true, restoreFocusToNotes: false)
    }
}

private struct FloatingNotesEditableTitleView: NSViewRepresentable {
    let resolvedTitle: MeetingFloatingNotesResolvedTitle
    let palette: GlassPillPalette
    let menuHandler: FloatingNotesMenuHandler
    let onCommitTitle: (String?) -> Void

    func makeNSView(context: Context) -> FloatingNotesTitleNSView {
        let view = FloatingNotesTitleNSView()
        view.resolvedTitle = resolvedTitle
        view.palette = palette
        view.menuHandler = menuHandler
        view.onCommitTitle = onCommitTitle
        return view
    }

    func updateNSView(_ nsView: FloatingNotesTitleNSView, context: Context) {
        nsView.menuHandler = menuHandler
        nsView.onCommitTitle = onCommitTitle
        if nsView.resolvedTitle != resolvedTitle {
            nsView.resolvedTitle = resolvedTitle
        }
        if nsView.palette.kind != palette.kind {
            nsView.palette = palette
        }
    }
}

/// NSScrollView hosting a stationary `CAGradientLayer` mask so scrolled notes soften
/// 8pt under the pinned title and fade from 36pt down to clear at 12pt over the flag.
private final class FloatingNotesFadeScrollView: NSScrollView {
    private struct MaskCacheKey: Equatable {
        let size: CGSize
        let isFlipped: Bool
        let hasTopFade: Bool
    }

    private let maskGradientLayer = CAGradientLayer()
    private var boundsObserver: NSObjectProtocol?
    private var lastMaskKey: MaskCacheKey?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        maskGradientLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        maskGradientLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        layer?.mask = maskGradientLayer
        contentView.postsBoundsChangedNotifications = true
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateMaskGradient()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateMaskGradient()
    }

    override func layout() {
        super.layout()
        updateMaskGradient()
    }

    func updateMaskGradient() {
        wantsLayer = true
        if layer?.mask !== maskGradientLayer {
            layer?.mask = maskGradientLayer
        }
        let rect = bounds
        guard rect.height > 44, rect.width > 0 else {
            let key = MaskCacheKey(size: rect.size, isFlipped: false, hasTopFade: false)
            guard key != lastMaskKey else { return }
            lastMaskKey = key
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            maskGradientLayer.frame = rect
            maskGradientLayer.colors = [NSColor.white.cgColor, NSColor.white.cgColor]
            maskGradientLayer.locations = [0, 1]
            CATransaction.commit()
            return
        }

        let isFlippedLayer = layer?.isGeometryFlipped ?? true
        let scrollOffset = contentView.bounds.origin.y
        let topFadeHeight: CGFloat = scrollOffset > 0.5 ? 8.0 : 0.0
        let key = MaskCacheKey(size: rect.size, isFlipped: isFlippedLayer, hasTopFade: topFadeHeight > 0)
        guard key != lastMaskKey else { return }
        lastMaskKey = key
        let bottomClearHeight: CGFloat = 12.0
        let bottomOpaqueDistance: CGFloat = 36.0

        let h = rect.height
        let topFrac = min(0.2, topFadeHeight / h)
        let bottomOpaqueFrac = max(topFrac + 0.02, min(0.99, (h - bottomOpaqueDistance) / h))
        let bottomClearFrac = max(bottomOpaqueFrac + 0.01, min(1.0, (h - bottomClearHeight) / h))

        let opaque = NSColor.white.cgColor
        let clear = NSColor.white.withAlphaComponent(0.0).cgColor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskGradientLayer.frame = rect
        if isFlippedLayer {
            if topFrac > 0 {
                maskGradientLayer.colors = [clear, opaque, opaque, clear, clear]
                maskGradientLayer.locations = [
                    0.0 as NSNumber,
                    topFrac as NSNumber,
                    bottomOpaqueFrac as NSNumber,
                    bottomClearFrac as NSNumber,
                    1.0 as NSNumber,
                ]
            } else {
                maskGradientLayer.colors = [opaque, opaque, clear, clear]
                maskGradientLayer.locations = [
                    0.0 as NSNumber,
                    bottomOpaqueFrac as NSNumber,
                    bottomClearFrac as NSNumber,
                    1.0 as NSNumber,
                ]
            }
        } else {
            let flippedBottomClear = 1.0 - bottomClearFrac
            let flippedBottomOpaque = 1.0 - bottomOpaqueFrac
            let flippedTop = 1.0 - topFrac
            if topFrac > 0 {
                maskGradientLayer.colors = [clear, clear, opaque, opaque, clear]
                maskGradientLayer.locations = [
                    0.0 as NSNumber,
                    flippedBottomClear as NSNumber,
                    flippedBottomOpaque as NSNumber,
                    flippedTop as NSNumber,
                    1.0 as NSNumber,
                ]
            } else {
                maskGradientLayer.colors = [clear, clear, opaque, opaque]
                maskGradientLayer.locations = [
                    0.0 as NSNumber,
                    flippedBottomClear as NSNumber,
                    flippedBottomOpaque as NSNumber,
                    1.0 as NSNumber,
                ]
            }
        }
        CATransaction.commit()
    }
}

private final class FloatingNotesInnerTextView: NSTextView, NSLayoutManagerDelegate, NSTextStorageDelegate {
    var placeholderText = ""
    var placeholderNSColor: NSColor = .secondaryLabelColor
    var primaryNSColor: NSColor = .labelColor
    var bulletMarkerNSColor: NSColor = .secondaryLabelColor
    var bodyFont: NSFont = NSFont.systemFont(ofSize: 13, weight: .regular)
    var lastAppliedPaletteKind: GlassPillPalette.Kind?
    var menuHandler: FloatingNotesMenuHandler?
    var onBulletStateChanged: (() -> Void)?

    private var isRestylingBullets = false
    private var pendingRestyleRange: NSRange?
    private var cachedMetricsKey: (font: NSFont, primary: NSColor)?
    private var cachedSpaceWidth: CGFloat = 0
    private var cachedBulletWidth: CGFloat = 0
    private var cachedParagraphStyles: [CGFloat: NSParagraphStyle] = [:]

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let panel = window as? FloatingMeetingNotesPanel {
            panel.notesTextView = self
        }
    }

    override func didChangeText() {
        super.didChangeText()
        if let pending = pendingRestyleRange {
            pendingRestyleRange = nil
            restyleParagraphs(intersecting: pending)
        } else {
            restyleAllParagraphs()
        }
        needsDisplay = true
        onBulletStateChanged?()
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        if !stillSelectingFlag {
            resetBodyTypingAttributes()
            onBulletStateChanged?()
        }
    }

    func resetBodyTypingAttributes() {
        typingAttributes = [
            .font: bodyFont,
            .foregroundColor: primaryNSColor,
            .paragraphStyle: bodyParagraphStyle(headIndent: 0),
            .kern: 0 as NSNumber,
        ]
    }

    private func bodyParagraphStyle(headIndent: CGFloat) -> NSParagraphStyle {
        if let cached = cachedParagraphStyles[headIndent] {
            return cached
        }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2
        style.firstLineHeadIndent = 0
        style.headIndent = headIndent
        cachedParagraphStyles[headIndent] = style
        return style
    }

    func restyleAllParagraphs() {
        pendingRestyleRange = nil
        restyleParagraphs(intersecting: nil)
    }

    private func restyleParagraphs(intersecting targetRange: NSRange?) {
        guard !isRestylingBullets, let storage = textStorage else { return }
        isRestylingBullets = true
        undoManager?.disableUndoRegistration()
        defer {
            undoManager?.enableUndoRegistration()
            isRestylingBullets = false
            resetBodyTypingAttributes()
        }

        let nsText = storage.string as NSString
        let fullLength = nsText.length
        guard fullLength > 0 else { return }

        let targetLineRange: NSRange
        if let targetRange {
            let loc = min(max(0, targetRange.location), fullLength)
            let len = min(max(0, targetRange.length), fullLength - loc)
            targetLineRange = nsText.lineRange(for: NSRange(location: loc, length: len))
        } else {
            targetLineRange = NSRange(location: 0, length: fullLength)
        }
        guard targetLineRange.length > 0 else { return }

        let savedSelection = selectedRanges

        storage.beginEditing()
        storage.setAttributes(
            [
                .font: bodyFont,
                .foregroundColor: primaryNSColor,
                .paragraphStyle: bodyParagraphStyle(headIndent: 0),
                .kern: 0 as NSNumber,
            ],
            range: targetLineRange
        )

        if cachedMetricsKey?.font != bodyFont || cachedMetricsKey?.primary != primaryNSColor {
            cachedMetricsKey = (bodyFont, primaryNSColor)
            cachedSpaceWidth = (" " as NSString).size(withAttributes: [.font: bodyFont]).width
            let bulletMeasureString = resolvedBulletGlyph() != 0 ? "•" : "-"
            cachedBulletWidth = (bulletMeasureString as NSString).size(withAttributes: [.font: bodyFont]).width
        }
        let spaceWidth = cachedSpaceWidth
        let bulletWidth = cachedBulletWidth

        let scopedSlice = nsText.substring(with: targetLineRange) as NSString
        let lines = FloatingNotesBulletEditor.lineContentRanges(in: scopedSlice)
        for localLine in lines {
            let line = NSRange(location: targetLineRange.location + localLine.location, length: localLine.length)
            guard let bullet = FloatingNotesBulletEditor.parseBulletLine(in: nsText, lineRange: line) else {
                continue
            }
            let headIndent = CGFloat(bullet.level + 1) * 16.0
            let paragraphStyle = bodyParagraphStyle(headIndent: headIndent)
            // Extend through trailing newline when present so empty lines keep paragraph indentation.
            var fullLineLength = line.length
            if line.upperBound < fullLength {
                fullLineLength += 1
                if nsText.character(at: line.upperBound) == 0x0D,
                   line.upperBound + 1 < fullLength,
                   nsText.character(at: line.upperBound + 1) == 0x0A {
                    fullLineLength += 1
                }
            }
            let applyLineRange = NSRange(location: line.location, length: fullLineLength)
            storage.addAttribute(.paragraphStyle, value: paragraphStyle, range: applyLineRange)

            if bullet.indentLength > 0 {
                let indentRange = NSRange(location: bullet.lineRange.location, length: bullet.indentLength)
                let spaceKern = 8.0 - spaceWidth
                storage.addAttribute(.kern, value: spaceKern as NSNumber, range: indentRange)
            }

            let markerAndSpaceRange = NSRange(location: bullet.markerRange.location, length: 2)
            storage.addAttribute(.foregroundColor, value: bulletMarkerNSColor, range: markerAndSpaceRange)
            storage.addAttribute(.floatingNotesBulletMarker, value: true, range: bullet.markerRange)

            let trailingSpaceRange = NSRange(location: bullet.markerRange.location + 1, length: 1)
            let spaceAfterBulletKern = 16.0 - bulletWidth - spaceWidth
            storage.addAttribute(.kern, value: spaceAfterBulletKern as NSNumber, range: trailingSpaceRange)
        }
        storage.endEditing()

        if !savedSelection.isEmpty {
            selectedRanges = savedSelection
        }
    }

    private func resolvedBulletGlyph(for font: NSFont? = nil) -> CGGlyph {
        let targetFont = font ?? bodyFont
        var bulletChar: [UniChar] = [0x2022]
        var bulletGlyph: CGGlyph = 0
        if CTFontGetGlyphsForCharacters(targetFont as CTFont, &bulletChar, &bulletGlyph, 1) {
            return bulletGlyph
        }
        return 0
    }

    // MARK: - NSLayoutManagerDelegate (TextKit 1 Bullet Substitution)

    func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
        properties props: UnsafePointer<NSLayoutManager.GlyphProperty>,
        characterIndexes charIndexes: UnsafePointer<Int>,
        font aFont: NSFont,
        forGlyphRange glyphRange: NSRange
    ) -> Int {
        guard glyphRange.length > 0, let storage = textStorage else { return 0 }
        let minChar = charIndexes[0]
        let maxChar = charIndexes[glyphRange.length - 1]
        guard minChar >= 0, maxChar >= minChar, maxChar < storage.length else { return 0 }

        var hasMarker = false
        for i in 0..<glyphRange.length {
            let idx = charIndexes[i]
            if idx < storage.length,
               storage.attribute(.floatingNotesBulletMarker, at: idx, effectiveRange: nil) != nil {
                hasMarker = true
                break
            }
        }
        guard hasMarker else { return 0 }

        let bulletGlyph = resolvedBulletGlyph(for: aFont)
        guard bulletGlyph != 0 else { return 0 }

        let mutableGlyphs = UnsafeMutablePointer<CGGlyph>.allocate(capacity: glyphRange.length)
        defer { mutableGlyphs.deallocate() }
        for i in 0..<glyphRange.length {
            let charIndex = charIndexes[i]
            if charIndex < storage.length,
               storage.attribute(.floatingNotesBulletMarker, at: charIndex, effectiveRange: nil) != nil {
                mutableGlyphs[i] = bulletGlyph
            } else {
                mutableGlyphs[i] = glyphs[i]
            }
        }
        layoutManager.setGlyphs(
            mutableGlyphs,
            properties: props,
            characterIndexes: charIndexes,
            font: aFont,
            forGlyphRange: glyphRange
        )
        return glyphRange.length
    }

    // MARK: - NSTextStorageDelegate

    func textStorage(
        _ textStorage: NSTextStorage,
        didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        guard !isRestylingBullets, editedMask.contains(.editedCharacters) else { return }
        if let existing = pendingRestyleRange {
            pendingRestyleRange = NSUnionRange(existing, editedRange)
        } else {
            pendingRestyleRange = editedRange
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, let pending = self.pendingRestyleRange else { return }
            self.pendingRestyleRange = nil
            self.restyleParagraphs(intersecting: pending)
        }
    }

    // MARK: - Structural Bullet Editing

    private func applyBulletEdit(_ edit: FloatingNotesBulletEditor.Edit, undoActionName: String) {
        guard let storage = textStorage,
              shouldChangeText(in: edit.replaceRange, replacementString: edit.replacement) else {
            return
        }
        storage.replaceCharacters(in: edit.replaceRange, with: edit.replacement)
        undoManager?.setActionName(undoActionName)
        let maxLoc = (storage.string as NSString).length
        let clampedLoc = min(max(0, edit.newSelection.location), maxLoc)
        let clampedLen = min(edit.newSelection.length, max(0, maxLoc - clampedLoc))
        selectedRange = NSRange(location: clampedLoc, length: clampedLen)
        didChangeText()
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        if !hasMarkedText(),
           let inserted = insertString as? String,
           inserted == " ",
           let edit = FloatingNotesBulletEditor.editForSpaceAfterStar(in: string, selection: selectedRange()) {
            applyBulletEdit(edit, undoActionName: "Bulleted List")
            return
        }
        super.insertText(insertString, replacementRange: replacementRange)
    }

    override func insertNewline(_ sender: Any?) {
        if !hasMarkedText(),
           let edit = FloatingNotesBulletEditor.editForReturn(in: string, selection: selectedRange()) {
            applyBulletEdit(edit, undoActionName: "New Bullet")
            return
        }
        super.insertNewline(sender)
    }

    override func deleteBackward(_ sender: Any?) {
        if !hasMarkedText(),
           let edit = FloatingNotesBulletEditor.editForBackspace(in: string, selection: selectedRange()) {
            applyBulletEdit(edit, undoActionName: "Remove Bullet")
            return
        }
        super.deleteBackward(sender)
    }

    override func insertTab(_ sender: Any?) {
        guard !hasMarkedText() else {
            super.insertTab(sender)
            return
        }
        switch FloatingNotesBulletEditor.editForTab(in: string, selection: selectedRange(), isBacktab: false) {
        case .apply(let edit):
            applyBulletEdit(edit, undoActionName: "Indent Bullet")
        case .swallow:
            return
        }
    }

    override func insertBacktab(_ sender: Any?) {
        guard !hasMarkedText() else {
            super.insertBacktab(sender)
            return
        }
        switch FloatingNotesBulletEditor.editForTab(in: string, selection: selectedRange(), isBacktab: true) {
        case .apply(let edit):
            applyBulletEdit(edit, undoActionName: "Outdent Bullet")
        case .swallow:
            return
        }
    }

    override func paste(_ sender: Any?) {
        guard let raw = NSPasteboard.general.string(forType: .string) else {
            super.paste(sender)
            return
        }
        let normalized = FloatingNotesBulletEditor.normalizePastedPlainText(raw)
        let targetRange = selectedRange()
        guard let storage = textStorage,
              shouldChangeText(in: targetRange, replacementString: normalized) else {
            return
        }
        storage.replaceCharacters(in: targetRange, with: normalized)
        let end = targetRange.location + (normalized as NSString).length
        selectedRange = NSRange(location: end, length: 0)
        didChangeText()
    }

    func toggleBulletsOnSelection() {
        let edit = FloatingNotesBulletEditor.editForToggleBullets(in: string, selection: selectedRange())
        applyBulletEdit(edit, undoActionName: "Bulleted List")
    }

    func isSelectionInsideBullet() -> Bool {
        let nsText = string as NSString
        let (_, firstIndex, lastIndex) = FloatingNotesBulletEditor.selectedLineRangeIndices(
            in: nsText,
            selection: selectedRange()
        )
        let lines = FloatingNotesBulletEditor.lineContentRanges(in: nsText)
        guard firstIndex < lines.count, lastIndex < lines.count else { return false }
        return lines[firstIndex...lastIndex].contains {
            FloatingNotesBulletEditor.parseBulletLine(in: nsText, lineRange: $0) != nil
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if let menuHandler {
            menuHandler.actions.isBulletAtSelection = isSelectionInsideBullet()
            return menuHandler.buildMenu(textView: self)
        }
        return super.menu(for: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholderText.isEmpty else { return }
        let linePadding = textContainer?.lineFragmentPadding ?? 5
        let origin = CGPoint(x: textContainerOrigin.x + linePadding, y: textContainerOrigin.y)
        let maxWidth = max(40, bounds.width - origin.x - textContainerInset.width)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        let attributes: [NSAttributedString.Key: Any] = [
            .font: bodyFont,
            .foregroundColor: placeholderNSColor,
            .paragraphStyle: paragraph,
        ]
        let rect = CGRect(
            x: origin.x,
            y: origin.y,
            width: maxWidth,
            height: max(20, bounds.height - origin.y)
        )
        (placeholderText as NSString).draw(
            with: rect,
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attributes
        )
    }

    override func cancelOperation(_ sender: Any?) {
        window?.cancelOperation(sender)
    }
}

private struct FloatingNotesTextView: NSViewRepresentable {
    @Binding var text: String
    let palette: GlassPillPalette
    let menuHandler: FloatingNotesMenuHandler
    let onBindTextView: (FloatingNotesInnerTextView) -> Void
    let onBulletStateChanged: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> FloatingNotesFadeScrollView {
        let scrollView = FloatingNotesFadeScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 36, right: 0)
        scrollView.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: 36, right: 0)

        let contentSize = scrollView.contentSize
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        textStorage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(size: CGSize(width: max(contentSize.width, 100), height: .greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        layoutManager.addTextContainer(textContainer)

        let textView = FloatingNotesInnerTextView(
            frame: CGRect(origin: .zero, size: contentSize),
            textContainer: textContainer
        )
        textView.minSize = CGSize(width: 0, height: contentSize.height)
        textView.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]

        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.bodyFont = NSFont.systemFont(ofSize: 13, weight: .regular)
        textView.font = textView.bodyFont
        // 11 + 5 lineFragmentPadding = exact 16pt margin matching title and icon ink.
        textView.textContainerInset = NSSize(width: 11, height: 2)
        textView.placeholderText = "Only you can see this. Notes merge into your summary when you stop."
        textView.delegate = context.coordinator
        textView.menuHandler = menuHandler
        textView.onBulletStateChanged = onBulletStateChanged
        layoutManager.delegate = textView
        textStorage.delegate = textView

        applyPalette(to: textView, force: true)
        textView.string = text
        textView.restyleAllParagraphs()
        scrollView.documentView = textView
        onBindTextView(textView)
        scrollView.updateMaskGradient()
        return scrollView
    }

    func updateNSView(_ scrollView: FloatingNotesFadeScrollView, context: Context) {
        context.coordinator.text = $text
        guard let textView = scrollView.documentView as? FloatingNotesInnerTextView else { return }
        textView.menuHandler = menuHandler
        textView.onBulletStateChanged = onBulletStateChanged
        onBindTextView(textView)
        applyPalette(to: textView, force: false)
        guard !context.coordinator.isSyncingFromView, textView.string != text else { return }
        let selectedRanges = textView.selectedRanges
        textView.string = text
        textView.restyleAllParagraphs()
        let length = (text as NSString).length
        let clampedRanges = selectedRanges.map { rangeValue -> NSValue in
            let r = rangeValue.rangeValue
            let loc = min(r.location, length)
            let len = min(r.length, max(0, length - loc))
            return NSValue(range: NSRange(location: loc, length: len))
        }
        if !clampedRanges.isEmpty {
            textView.selectedRanges = clampedRanges
        }
        textView.needsDisplay = true
        scrollView.updateMaskGradient()
    }

    private func applyPalette(to textView: FloatingNotesInnerTextView, force: Bool) {
        guard force || textView.lastAppliedPaletteKind != palette.kind else { return }
        textView.lastAppliedPaletteKind = palette.kind
        textView.primaryNSColor = palette.nsPrimaryColor
        textView.placeholderNSColor = palette.nsHintColor
        textView.bulletMarkerNSColor = palette.nsBulletMarkerColor
        textView.insertionPointColor = palette.nsPrimaryColor
        textView.selectedTextAttributes = [.backgroundColor: palette.nsSelectionColor]
        textView.restyleAllParagraphs()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var isSyncingFromView = false

        init(text: Binding<String>) {
            self.text = text
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            isSyncingFromView = true
            defer { isSyncingFromView = false }
            if text.wrappedValue != textView.string {
                text.wrappedValue = textView.string
            }
        }
    }
}

private struct MeetingFloatingNotesEditorView: View {
    @Bindable var notepad: MeetingNotepad
    let palette: GlassPillPalette
    let menuHandler: FloatingNotesMenuHandler
    let onBindTextView: (FloatingNotesInnerTextView) -> Void
    let onBulletStateChanged: () -> Void

    var body: some View {
        FloatingNotesTextView(
            text: $notepad.liveNotes,
            palette: palette,
            menuHandler: menuHandler,
            onBindTextView: onBindTextView,
            onBulletStateChanged: onBulletStateChanged
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct FloatingNotesGlassBackground: View {
    let style: GlassPillSurfaceStyle
    let isActive: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: MeetingFloatingNotesWindowPolicy.cornerRadius, style: .continuous)
        let light = style == .clear && colorScheme == .light
        let increasedContrast = colorSchemeContrast == .increased
        let veilOpacity = FloatingNotesSurfaceAppearance.veilOpacity(
            style: style,
            isLight: light,
            usesSystemGlass: GlassPillSurface.usesSystemGlass,
            isFocusedOrHovered: isActive,
            reduceTransparency: reduceTransparency,
            increasedContrast: increasedContrast
        )
        let veilBase: Color = (style == .clear && light) ? .white : GlassPillPalette.warmInk
        let veil = veilBase.opacity(veilOpacity)

        Group {
            if reduceTransparency {
                shape.fill(veil)
            } else if #available(macOS 26.0, *) {
                ZStack {
                    Color.clear.glassEffect(.clear, in: shape)
                    shape.fill(veil)
                }
            } else {
                ZStack {
                    if light {
                        LightHudMaterialBackground()
                    } else {
                        DarkHudMaterialBackground()
                    }
                    veil
                }
                .clipShape(shape)
            }
        }
        .animation(
            (reduceTransparency || increasedContrast)
                ? nil
                : (isActive ? .easeOut(duration: 0.16) : .easeOut(duration: 0.35).delay(0.25)),
            value: isActive
        )
        .overlay {
            let rimStops: [Gradient.Stop] = light
                ? [
                    .init(color: .white.opacity(0.88), location: 0),
                    .init(color: .white.opacity(0.18), location: 0.28),
                    .init(color: .white.opacity(0.04), location: 0.56),
                    .init(color: .white.opacity(0.45), location: 1),
                ]
                : [
                    .init(color: .white.opacity(0.32), location: 0),
                    .init(color: .white.opacity(0.10), location: 0.28),
                    .init(color: .white.opacity(0.03), location: 0.56),
                    .init(color: .white.opacity(0.18), location: 1),
                ]
            ZStack {
                if light {
                    shape.stroke(Color.black.opacity(0.08), lineWidth: 1.25)
                }
                shape.stroke(
                    LinearGradient(
                        stops: rimStops,
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.75
                )
            }
            .allowsHitTesting(false)
        }
    }
}

struct MeetingFloatingNotesView: View {
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let appState: AppState
    let manager: MeetingRecorderManager
    let controller: MeetingFloatingNotesWindowController

    @State private var isWindowHovered = false
    @State private var didFlagMoment = false
    @State private var isFlagHovered = false
    @State private var resetFlagTask: Task<Void, Never>?
    @State private var flagTooltipToken = UUID()
    @State private var menuHandler = FloatingNotesMenuHandler(
        actions: FloatingNotesMenuActions(
            canFlag: true,
            showsFlag: true,
            isPinned: true,
            isBulletAtSelection: false,
            onToggleBullets: {},
            onFlagMoment: {},
            onTogglePin: {},
            onOpenInResonant: {}
        )
    )
    @State private var weakTextView = WeakTextViewBox()

    var body: some View {
        let surfaceStyle = GlassPillFeatureFlag.surfaceStyle(settings: appState.settingsManager)
        let palette = GlassPillPalette.resolve(surfaceStyle: surfaceStyle, colorScheme: systemColorScheme)
        let resolvedTitle = MeetingFloatingNotesWindowPolicy.resolveTitle(
            suggestedTitle: manager.activeSession?.suggestedTitle,
            calendarTitle: manager.activeSession?.captureContext?.effectiveTitle,
            startedAt: manager.activeSession?.startedAt ?? Date()
        )

        let listeningFrom = GlassPillListeningFrom.resolve(
            micName: manager.activeMicrophoneName,
            captureMode: manager.captureMode,
            systemDeviceName: manager.activeSystemAudioDeviceName,
            detectedAppName: manager.activeSession?.detectedApp?.name,
            healthSubtype: appState.meetingCompanionState.audioHealthSubtype,
            hasHealthWarning: appState.meetingCompanionState.audioHealthMessage != nil
        )
        let hasWarning = listeningFrom.micStatus == .silentWarning || listeningFrom.systemStatus == .silentWarning
        let warningLabel = listeningFrom.micStatus == .silentWarning ? "Mic silent" : "Not heard"
        let sourceSummary = "You: \(listeningFrom.micLabel) · Them: \(listeningFrom.systemLabel)"
        let bookmarkCount = manager.notepad.bookmarks.count
        let isFinalizing = manager.isFinalizing || !manager.isRecording
        let canFlag = !manager.isPaused && !isFinalizing

        syncMenuAndPanelCallbacks(
            canFlag: canFlag,
            showsFlag: !isFinalizing
        )

        return ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                // Pinned 34pt drag band: editable title left, hover-revealed close right
                ZStack {
                    FloatingNotesDragArea(menuHandler: menuHandler)
                        .zIndex(0)

                    HStack(spacing: 4) {
                        FloatingNotesEditableTitleView(
                            resolvedTitle: resolvedTitle,
                            palette: palette,
                            menuHandler: menuHandler
                        ) { committed in
                            commitTitle(committed)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        FloatingNotesCloseButton(
                            isWindowHovered: isWindowHovered,
                            palette: palette
                        ) {
                            controller.hide()
                        }
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, 8)
                    .zIndex(1)
                }
                .frame(height: 34)
                .zIndex(1)

                MeetingFloatingNotesEditorView(
                    notepad: manager.notepad,
                    palette: palette,
                    menuHandler: menuHandler,
                    onBindTextView: { textView in
                        weakTextView.value = textView
                        if let panel = textView.window as? FloatingMeetingNotesPanel {
                            bindPanelCallbacks(panel)
                        }
                    },
                    onBulletStateChanged: {
                        menuHandler.actions.isBulletAtSelection = weakTextView.value?.isSelectionInsideBullet() ?? false
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .zIndex(0)
            }
            .zIndex(0)

            // Quiet bottom overlay: warning-only bottom-left, subtle flag bottom-right
            if hasWarning || !isFinalizing {
                HStack(spacing: 8) {
                    if hasWarning {
                        warningCueView(
                            warningLabel: warningLabel,
                            sourceSummary: sourceSummary,
                            compactOnly: didFlagMoment,
                            palette: palette
                        )
                    }

                    Spacer(minLength: 8)

                    if !isFinalizing {
                        cornerFlagView(
                            bookmarkCount: bookmarkCount,
                            isPaused: manager.isPaused,
                            palette: palette
                        )
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 5)
                .padding(.bottom, 5)
                .zIndex(2)
            }

            AlwaysActiveHoverOverlay { hovering, _ in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                    isWindowHovered = hovering
                }
            }
            .zIndex(3)
        }
        .background(
            FloatingNotesGlassBackground(
                style: surfaceStyle,
                isActive: controller.isWindowKey || isWindowHovered
            )
        )
        .environment(\.glassPillPalette, palette)
        .environment(\.colorScheme, surfaceStyle == .clear ? systemColorScheme : .dark)
        .onDisappear {
            isWindowHovered = false
            resetFlagTask?.cancel()
            resetFlagTask = nil
            FloatingTooltipPresenter.shared.hide(token: flagTooltipToken)
        }
    }

    @ViewBuilder
    private func warningCueView(
        warningLabel: String,
        sourceSummary: String,
        compactOnly: Bool,
        palette: GlassPillPalette
    ) -> some View {
        Group {
            if compactOnly {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(palette.warning)
                            .frame(width: 6, height: 6)
                        Text(warningLabel)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.warning)
                            .fixedSize()
                    }
                    Circle()
                        .fill(palette.warning)
                        .frame(width: 6, height: 6)
                }
            } else {
                HStack(spacing: 5) {
                    Circle()
                        .fill(palette.warning)
                        .frame(width: 6, height: 6)
                    Text(warningLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.warning)
                        .fixedSize()
                }
            }
        }
        .frame(height: 32)
        .overlay {
            InstantPillTooltip(
                title: "Listening from",
                subtitle: sourceSummary,
                edge: .above
            )
        }
    }

    @ViewBuilder
    private func cornerFlagView(
        bookmarkCount: Int,
        isPaused: Bool,
        palette: GlassPillPalette
    ) -> some View {
        HStack(spacing: 4) {
            if didFlagMoment {
                Text(bookmarkCount >= 2 ? "Flagged · \(bookmarkCount)" : "Flagged")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.detail)
                    .fixedSize()
                    .transition(reduceMotion ? .identity : .opacity)
            }

            Button {
                triggerFlagMoment()
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isFlagHovered && !isPaused ? palette.rowHover : .clear)
                        .frame(width: 24, height: 24)

                    Image(systemName: didFlagMoment ? "flag.fill" : "flag")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(
                            isPaused
                                ? palette.ink.opacity(0.20)
                                : (didFlagMoment || isFlagHovered ? palette.primary : palette.ink.opacity(0.40))
                        )
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.72),
                            value: didFlagMoment
                        )
                }
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(FloatingNotesFlagButtonStyle(isEnabled: !isPaused, reduceMotion: reduceMotion))
            .disabled(isPaused)
            .overlay {
                AlwaysActiveHoverOverlay { hovering, screenRect in
                    isFlagHovered = hovering
                    updateFlagTooltip(
                        hovering: hovering,
                        screenRect: screenRect,
                        isPaused: isPaused,
                        bookmarkCount: bookmarkCount
                    )
                }
            }
            .clickableCursor()
            .accessibilityLabel("Flag this moment")
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: didFlagMoment)
    }

    private func updateFlagTooltip(
        hovering: Bool,
        screenRect: CGRect,
        isPaused: Bool,
        bookmarkCount: Int
    ) {
        if hovering, !didFlagMoment, !screenRect.isEmpty {
            let subtitle: String? = if isPaused {
                nil
            } else if bookmarkCount > 0 {
                "\(bookmarkCount) flagged · ⌘D"
            } else {
                "⌘D"
            }
            FloatingTooltipPresenter.shared.show(
                title: isPaused ? "Recording paused" : "Flag this moment",
                subtitle: subtitle,
                isFallback: false,
                anchorScreenRect: screenRect,
                preferredEdge: .above,
                token: flagTooltipToken
            )
        } else {
            FloatingTooltipPresenter.shared.hide(token: flagTooltipToken)
        }
    }

    private func triggerFlagMoment() {
        guard !manager.isPaused, !manager.isFinalizing, manager.isRecording else { return }
        guard appState.addMeetingBookmark() != nil else { return }
        FloatingTooltipPresenter.shared.hide(token: flagTooltipToken)
        didFlagMoment = true
        resetFlagTask?.cancel()
        resetFlagTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            didFlagMoment = false
        }
    }

    private func commitTitle(_ normalized: String?) {
        manager.updateActiveTitle(normalized)
        appState.meetingCompanionState.title = normalized ?? manager.activeSession?.captureContext?.effectiveTitle
    }

    private func syncMenuAndPanelCallbacks(canFlag: Bool, showsFlag: Bool) {
        menuHandler.actions = FloatingNotesMenuActions(
            canFlag: canFlag,
            showsFlag: showsFlag,
            isPinned: controller.isPinned,
            isBulletAtSelection: weakTextView.value?.isSelectionInsideBullet() ?? false,
            onToggleBullets: {
                weakTextView.value?.toggleBulletsOnSelection()
            },
            onFlagMoment: {
                triggerFlagMoment()
            },
            onTogglePin: {
                controller.isPinned.toggle()
            },
            onOpenInResonant: {
                appState.openActiveMeetingInMainWindow()
            }
        )
        if let panel = weakTextView.value?.window as? FloatingMeetingNotesPanel {
            bindPanelCallbacks(panel)
        }
    }

    private func bindPanelCallbacks(_ panel: FloatingMeetingNotesPanel) {
        panel.onFlagMoment = {
            triggerFlagMoment()
        }
        panel.onOpenInResonant = {
            appState.openActiveMeetingInMainWindow()
        }
        panel.onToggleBullets = {
            weakTextView.value?.toggleBulletsOnSelection()
        }
    }
}

@MainActor
private final class WeakTextViewBox {
    weak var value: FloatingNotesInnerTextView?
}

private struct FloatingNotesFlagButtonStyle: ButtonStyle {
    let isEnabled: Bool
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        let pressed = isEnabled && configuration.isPressed
        configuration.label
            .scaleEffect(pressed ? 0.92 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: pressed)
    }
}

private struct FloatingNotesCloseButton: View {
    let isWindowHovered: Bool
    let palette: GlassPillPalette
    let action: () -> Void

    @State private var isHovered = false
    @State private var tooltipToken = UUID()

    var body: some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHovered ? palette.rowHover : .clear)
                    .frame(width: 24, height: 24)

                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isHovered ? palette.primary : palette.ink.opacity(0.40))
            }
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isWindowHovered || isHovered ? 1.0 : 0.0)
        .overlay {
            AlwaysActiveHoverOverlay { hovering, screenRect in
                isHovered = hovering
                if hovering, !screenRect.isEmpty {
                    FloatingTooltipPresenter.shared.show(
                        title: "Hide notes",
                        subtitle: "Recording keeps running",
                        isFallback: false,
                        anchorScreenRect: screenRect,
                        preferredEdge: .above,
                        token: tooltipToken
                    )
                } else {
                    FloatingTooltipPresenter.shared.hide(token: tooltipToken)
                }
            }
        }
        .clickableCursor()
        .accessibilityLabel("Hide notes")
        .onDisappear {
            isHovered = false
            FloatingTooltipPresenter.shared.hide(token: tooltipToken)
        }
    }
}
