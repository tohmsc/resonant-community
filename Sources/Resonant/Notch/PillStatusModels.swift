import Foundation

/// Active unconfirmed or failed paste state held by the indicator so the user can
/// copy their saved dictation, see why pasting failed, or dismiss explicitly.
struct PasteRecoveryContext: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        case unconfirmed
        case couldNotPaste
        case accessibilityNeeded
        case accessibilityExpired
        case partialDelivery
        case pastedNotSent
    }

    let id: UUID
    let text: String
    let entryID: UUID?
    let reason: Reason
    var clipboardHoldDeadline: Date?
    var isCopiedToClipboard: Bool
    var didUserExplicitlyCopy: Bool = false

    var needsAccessibilitySettings: Bool {
        reason == .accessibilityNeeded || reason == .accessibilityExpired
    }

    var headline: String {
        if didUserExplicitlyCopy {
            return "Copied · Press ⌘V"
        }
        switch reason {
        case .unconfirmed:
            return "Paste unconfirmed"
        case .couldNotPaste:
            return "Couldn’t paste here"
        case .accessibilityNeeded:
            return "Accessibility is off"
        case .accessibilityExpired:
            return "Accessibility expired"
        case .partialDelivery:
            return "Part may be pasted"
        case .pastedNotSent:
            return "Pasted, not sent"
        }
    }

    /// Single-line quoted snippet of the saved dictation so the user immediately
    /// trusts their words were not lost.
    var previewSnippet: String? {
        let normalized = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !normalized.isEmpty else { return nil }
        if normalized.count <= 34 {
            return "“\(normalized)”"
        }
        let prefix = String(normalized.prefix(33))
        if let lastSpace = prefix.lastIndex(of: " "),
           prefix.distance(from: prefix.startIndex, to: lastSpace) >= 18 {
            return "“\(prefix[..<lastSpace])…”"
        }
        return "“\(prefix)…”"
    }

    var detailLine: String? {
        if didUserExplicitlyCopy {
            return "Press ⌘V to paste"
        }
        return previewSnippet
    }
}

/// Live status communicated inside the pill when a speech model switch buffers,
/// warms up, needs a download, or falls back.
struct PillModelStatus: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case warmingWhileListening(modelID: String, modelName: String)
        case bufferingAtStop(
            modelID: String,
            modelName: String,
            isDownloading: Bool,
            progress: Double?,
            fallback: ModelSwitchFallbackOption?
        )
        case needsDownload(
            modelID: String,
            modelName: String,
            sizeLabel: String,
            duringRecording: Bool,
            fallback: ModelSwitchFallbackOption?
        )
        case unavailable(
            modelName: String,
            detail: String,
            fallback: ModelSwitchFallbackOption?
        )
        case downloadingForNext(
            modelID: String,
            modelName: String,
            isLoading: Bool,
            progress: Double?,
            currentModelName: String?
        )
    }

    let id: UUID
    let kind: Kind

    var staysOpen: Bool {
        switch kind {
        case .bufferingAtStop, .needsDownload, .unavailable:
            return true
        case .warmingWhileListening, .downloadingForNext:
            return false
        }
    }
}
