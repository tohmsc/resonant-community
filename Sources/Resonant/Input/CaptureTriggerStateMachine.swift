import Foundation

/// Pure trigger transition state extracted from HotkeyManager.
///
/// This is intentionally small for now: it owns the fn+shift command chord
/// state and the related trigger suppression policy while OS event capture
/// remains in HotkeyManager.
struct CaptureTriggerStateMachine: Equatable {
    struct Configuration: Equatable {
        var mode: HotkeyMode
        var observesFnTrigger: Bool
        var hasCommandShortcut: Bool
        var observesCommandTrigger: Bool

        init(
            mode: HotkeyMode,
            observesFnTrigger: Bool,
            hasCommandShortcut: Bool,
            observesCommandTrigger: Bool? = nil
        ) {
            self.mode = mode
            self.observesFnTrigger = observesFnTrigger
            self.hasCommandShortcut = hasCommandShortcut
            self.observesCommandTrigger = observesCommandTrigger ?? observesFnTrigger
        }
    }

    enum CommandChordAction: Equatable {
        case startOrToggleCommand
        case endCommand
    }

    struct CommandChordTransition: Equatable {
        var action: CommandChordAction?
        var shouldCancelPendingHoldTrigger: Bool

        static let none = CommandChordTransition(
            action: nil,
            shouldCancelPendingHoldTrigger: false
        )
    }

    enum TriggerRefreshDecision: Equatable {
        case accept
        case suppressUntilReleased
    }

    private var commandChordDown = false
    private var commandChordStartedCommand = false
    private var suppressTriggerUntilReleased = false

    var isSuppressingTriggerUntilReleased: Bool {
        suppressTriggerUntilReleased
    }

    mutating func reset() {
        commandChordDown = false
        commandChordStartedCommand = false
        suppressTriggerUntilReleased = false
    }

    mutating func handleCommandChord(
        triggerDown: Bool,
        shiftDown: Bool,
        configuration: Configuration
    ) -> CommandChordTransition {
        guard configuration.hasCommandShortcut else {
            reset()
            return .none
        }

        let isPressed = triggerDown && shiftDown
        if isPressed {
            guard !commandChordDown else { return .none }
            commandChordDown = true
            commandChordStartedCommand = true
            suppressTriggerUntilReleased = true

            return CommandChordTransition(
                action: .startOrToggleCommand,
                shouldCancelPendingHoldTrigger: true
            )
        }

        let shouldEndCommand = commandChordDown && commandChordStartedCommand
        commandChordDown = false
        commandChordStartedCommand = false

        return shouldEndCommand
            ? CommandChordTransition(action: .endCommand, shouldCancelPendingHoldTrigger: false)
            : .none
    }

    mutating func handleCommandChord(
        functionDown: Bool,
        shiftDown: Bool,
        configuration: Configuration
    ) -> CommandChordTransition {
        handleCommandChord(
            triggerDown: functionDown,
            shiftDown: shiftDown,
            configuration: configuration
        )
    }

    mutating func handleTriggerRefresh(isPressed: Bool) -> TriggerRefreshDecision {
        guard suppressTriggerUntilReleased else { return .accept }

        if isPressed {
            return .suppressUntilReleased
        }

        suppressTriggerUntilReleased = false
        return .accept
    }

    func shouldDelayHoldStartForPossibleCommandChord(
        controlHeld: Bool,
        configuration: Configuration
    ) -> Bool {
        configuration.hasCommandShortcut
            && configuration.observesCommandTrigger
            && configuration.mode == .hold
            && !controlHeld
    }
}
