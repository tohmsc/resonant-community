import Foundation

enum HotkeyShortcutsLegend {
    struct ShortcutRow: Identifiable, Equatable, Encodable, Sendable {
        let id: String
        let action: String
        let prefix: String?
        let keys: [String]
    }

    nonisolated static func shortcutRows(
        mode: HotkeyMode,
        triggerKeycap: String,
        holdLockEnabled: Bool,
        doubleTapLockEnabled: Bool,
        commandShortcutEnabled: Bool
    ) -> [ShortcutRow] {
        var items: [ShortcutRow] = []
        switch mode {
        case .hold:
            items.append(ShortcutRow(id: "dictate", action: "Dictate", prefix: "Hold", keys: [triggerKeycap]))
            if holdLockEnabled {
                items.append(ShortcutRow(id: "lock-space", action: "Hands-free", prefix: nil, keys: [triggerKeycap, "Space"]))
            }
            if doubleTapLockEnabled {
                items.append(ShortcutRow(id: "lock-double-tap", action: "Hands-free", prefix: "Double-tap", keys: [triggerKeycap]))
            }
        case .toggle:
            items.append(ShortcutRow(id: "dictate", action: "Dictate (hands-free)", prefix: "Tap", keys: [triggerKeycap]))
        }
        items.append(ShortcutRow(id: "memo", action: "Memo", prefix: nil, keys: [triggerKeycap, "⌃ Control"]))
        if holdLockEnabled {
            items.append(ShortcutRow(id: "memo-lock", action: "Hands-free memo", prefix: nil, keys: [triggerKeycap, "⌃ Control", "Space"]))
        }
        if commandShortcutEnabled {
            items.append(ShortcutRow(id: "command", action: "Command", prefix: nil, keys: [triggerKeycap, "⇧ Shift"]))
        }
        return items
    }
}
