import Foundation

/// Dispatching an input event is not evidence that a composer accepted it.
enum DeliveryVerification: String, Codable, Sendable {
    case notRequested = "not_requested"
    case verified
    /// Dispatched and the target could have been read back, but the readback
    /// did not confirm the text.
    case unverified
    /// Dispatched to a target that offers no readback at all (terminals,
    /// Electron editors, chat composers that hide their AX value). Nothing
    /// went wrong; confirmation is simply not available there.
    case unverifiable
    case failed

    /// The user should be told and reminded: the text may not have landed.
    var needsRecovery: Bool { self == .unverified || self == .failed }

    /// Nothing confirmed that the target read the pasteboard, so the
    /// dictation stays on the clipboard for the recovery hold instead of
    /// being swapped out on the short confirmed-paste timer.
    var holdsRecoveryCopy: Bool { needsRecovery || self == .unverifiable }

    /// Input was posted and the target kept focus, without readback proof.
    var isDispatchedWithoutConfirmation: Bool { self == .unverified || self == .unverifiable }

    /// A repeat paste the user asked for has done its job.
    var completesRecoveryPaste: Bool { self == .verified || self == .unverifiable }

    static func historyLabel(for storedValue: String) -> String {
        switch storedValue {
        case "verified": return "Confirmed"
        case "unverified": return "Unconfirmed — transcript saved"
        case "unverifiable": return "Pasted — this app can't confirm"
        case "pending": return "Transcript saved before delivery"
        case "not_requested": return "Not requested"
        case "failed": return "Failed — transcript saved"
        default: return "Unknown — transcript saved"
        }
    }
}

/// Why a dispatched delivery ended without readback proof. Text-free, so it
/// is safe to report: it says which step of verification was unavailable.
enum DeliveryUnconfirmedReason: String, Sendable, CaseIterable {
    /// The target class never exposes a usable readback (see
    /// `TextInputTargetProfile.bypassesAXValueInsertion`).
    case targetBypassesReadback = "no_readback_profile"
    /// The target was Resonant's own window, which is never read back. Kept
    /// apart from `targetBypassesReadback` so it stays out of the bucket for
    /// terminals and Electron editors, and because the app's windows often
    /// have no text field for ⌘V to land in.
    case selfTarget = "self_target"
    /// A readback was expected but the focused element exposed no text.
    case noReadableElement = "no_readback_element"
    /// A read-only snapshot existed but did not show the text in time.
    case advisoryReadbackUnconfirmed = "advisory_readback_unconfirmed"
    case readbackUnchanged = "readback_unchanged"
    case readbackChangedWithoutText = "readback_changed_without_text"
    case readbackUnreadable = "readback_unreadable"

    /// Only a profile that by construction never reads back is unverifiable.
    /// A missing element stays unverified however often it recurs: it can
    /// mean no text field had focus, which is exactly when the user needs
    /// the notice, and repetition is no evidence that any paste landed.
    var verification: DeliveryVerification {
        switch self {
        case .targetBypassesReadback:
            return .unverifiable
        case .selfTarget, .noReadableElement, .advisoryReadbackUnconfirmed, .readbackUnchanged,
             .readbackChangedWithoutText, .readbackUnreadable:
            return .unverified
        }
    }
}

enum DeliveryRecoveryPolicy {
    static func destinationChanged(expectedPID: Int32?, currentPID: Int32?, sameWindow: Bool?, sameField: Bool?) -> Bool {
        expectedPID != currentPID || sameWindow == false || sameField == false
    }

    static func shouldKeepClipboard(copyRequested: Bool, verification: DeliveryVerification) -> Bool {
        copyRequested || verification.holdsRecoveryCopy
    }

    /// A dictation into Resonant's own window is unverified, with the usual
    /// notice and reminder. Until onboarding is complete it stays quiet: the
    /// practice dictation is made with the onboarding window frontmost, and
    /// that window shows the words itself.
    static func verification(
        delivered: Bool,
        unconfirmedReason: DeliveryUnconfirmedReason?,
        onboardingCompleted: Bool = true
    ) -> DeliveryVerification {
        guard delivered else { return .failed }
        if unconfirmedReason == .selfTarget, !onboardingCompleted { return .unverifiable }
        return unconfirmedReason?.verification ?? .verified
    }

    enum PendingReminderUpdate: Equatable {
        case unchanged
        case point(UUID)
        /// The delivered entry was the reminder and no longer is; an older
        /// undismissed entry may take its place.
        case requery
    }

    /// The reminder is the newest undismissed dictation, and a just-delivered
    /// entry is always the newest. Only losing the reminder needs history.
    static func pendingReminderUpdate(
        current: UUID?,
        deliveredEntryID: UUID,
        deliveredEntryNeedsReminder: Bool
    ) -> PendingReminderUpdate {
        if deliveredEntryNeedsReminder {
            return current == deliveredEntryID ? .unchanged : .point(deliveredEntryID)
        }
        return current == deliveredEntryID ? .requery : .unchanged
    }

    /// Accessibility can be unavailable on a perfectly usable terminal or web
    /// editor. Only positive evidence of unsuitable focus blocks dispatch.
    enum Focus: Equatable {
        case editable
        case unsuitable
        case unknown
    }

    static func focus(role: String?, subrole: String?, isTerminal: Bool) -> Focus {
        if subrole == "AXSecureTextField" { return .unsuitable }
        if isTerminal { return .unknown }
        switch role {
        case "AXTextField", "AXTextArea", "AXComboBox": return .editable
        case "AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXToolbar", "AXSlider":
            return .unsuitable
        default: return .unknown
        }
    }
}
