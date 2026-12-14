import Foundation

/// Pure selection-safety decisions for targets whose AX selection offsets drift
/// from the live caret (Microsoft Office desktop/web canvases).
enum SelectionReplacementSafety {
    enum PostEditAction: Equatable {
        case undo
        case copyOriginal
    }

    static func requiresLiveSelectionCheckBeforeKeyboardDispatch(
        targetKind: TextInputTargetProfile.Kind,
        bypassesAXValueInsertion: Bool,
        isSelectionTransform: Bool,
        expectedSelectedText: String?
    ) -> Bool {
        guard targetKind == .microsoftOfficeApp,
              bypassesAXValueInsertion,
              isSelectionTransform,
              let expected = expectedSelectedText,
              !expected.isEmpty else {
            return false
        }
        return true
    }

    static func liveSelectionMatches(
        liveSelectedText: String?,
        expectedSelectedText: String,
        selectionIdentityMatches: Bool
    ) -> Bool {
        guard selectionIdentityMatches, let liveSelectedText else { return false }
        return liveSelectedText == expectedSelectedText
    }

    static func focusedFieldStillMatchesCapturedTarget(
        hasCurrentField: Bool,
        hasCapturedField: Bool,
        fieldsEqual: Bool
    ) -> Bool {
        hasCurrentField && hasCapturedField && fieldsEqual
    }

    static func allowsAXRangeMutationForSelectionAction(
        targetKind: TextInputTargetProfile.Kind,
        bypassesAXValueInsertion: Bool
    ) -> Bool {
        !(targetKind == .microsoftOfficeApp && bypassesAXValueInsertion)
    }

    static func allowsRangeSliceFallbackForLiveSelection(
        targetKind: TextInputTargetProfile.Kind,
        bypassesAXValueInsertion: Bool
    ) -> Bool {
        !(targetKind == .microsoftOfficeApp && bypassesAXValueInsertion)
    }

    static func allowsUnverifiedKeyboardUndo(
        targetKind: TextInputTargetProfile.Kind,
        bypassesAXValueInsertion: Bool
    ) -> Bool {
        !(targetKind == .microsoftOfficeApp && bypassesAXValueInsertion)
    }

    static func postEditAction(
        targetKind: TextInputTargetProfile.Kind,
        bypassesAXValueInsertion: Bool,
        liveFocusedFieldMatchesTarget: Bool,
        liveSelectedText: String?,
        originalText: String,
        replacedText: String
    ) -> PostEditAction {
        if allowsUnverifiedKeyboardUndo(
            targetKind: targetKind,
            bypassesAXValueInsertion: bypassesAXValueInsertion
        ) {
            return .undo
        }
        guard liveFocusedFieldMatchesTarget,
              originalText != replacedText,
              let liveSelectedText,
              liveSelectedText == replacedText else {
            return .copyOriginal
        }
        return .undo
    }
}
