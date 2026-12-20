import AppKit

/// Builds the standard macOS application menu bar (`NSApp.mainMenu`) so
/// keyboard muscle memory (`⌘W`, `⌘H`, `⌥⌘H`, `⌘M`, `⌘,`, `⌘Q`, `⌘C`/`⌘V`),
/// the Window list, and the Help search bar work like a native Mac app.
@MainActor
enum MainMenuBuilder {
    static let indicatorDisplayMenuItemIdentifier = NSUserInterfaceItemIdentifier("resonant.window.indicatorDisplay")

    struct Actions {
        let checkForUpdates: Selector
        let openSettings: Selector
        let openSupport: Selector
        let exportDiagnosticReport: Selector
        /// ⌘Q: close the windows and keep running in the menu bar.
        let closeToMenuBar: Selector
        let target: AnyObject
        var togglePinCirclePosition: Selector? = nil
        var resetCirclePosition: Selector? = nil
        var resetPillPosition: Selector? = nil
        var togglePinIndicatorToThisScreen: Selector? = nil
    }

    struct BuiltMenus {
        let mainMenu: NSMenu
        let windowsMenu: NSMenu
        let helpMenu: NSMenu
    }

    static func build(appName: String = "Resonant", actions: Actions) -> BuiltMenus {
        let mainMenu = NSMenu()

        // MARK: Application menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: appName)

        let aboutItem = NSMenuItem(
            title: "About \(appName)",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        aboutItem.target = NSApp
        appMenu.addItem(aboutItem)

        appMenu.addItem(.separator())

        let updatesItem = NSMenuItem(
            title: "Check for Updates…",
            action: actions.checkForUpdates,
            keyEquivalent: ""
        )
        updatesItem.target = actions.target
        appMenu.addItem(updatesItem)

        let settingsItem = NSMenuItem(
            title: "Settings…",
            action: actions.openSettings,
            keyEquivalent: ","
        )
        settingsItem.target = actions.target
        appMenu.addItem(settingsItem)

        appMenu.addItem(.separator())

        let hideItem = NSMenuItem(
            title: "Hide \(appName)",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        hideItem.target = NSApp
        appMenu.addItem(hideItem)

        let hideOthersItem = NSMenuItem(
            title: "Hide Others",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        hideOthersItem.target = NSApp
        appMenu.addItem(hideOthersItem)

        let showAllItem = NSMenuItem(
            title: "Show All",
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        showAllItem.target = NSApp
        appMenu.addItem(showAllItem)

        appMenu.addItem(.separator())

        // Like Granola: ⌘Q puts Resonant away (no windows, no Dock icon, not
        // in Force Quit) and it keeps listening from the menu bar. Holding ⌥
        // turns it into a real quit, as does Quit in the menu bar icon's menu.
        let closeItem = NSMenuItem(
            title: "Close \(appName)",
            action: actions.closeToMenuBar,
            keyEquivalent: "q"
        )
        closeItem.target = actions.target
        closeItem.toolTip = "\(appName) keeps running in the menu bar."
        appMenu.addItem(closeItem)

        let quitItem = NSMenuItem(
            title: "Quit \(appName) Completely",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = [.command, .option]
        quitItem.isAlternate = true
        quitItem.target = NSApp
        appMenu.addItem(quitItem)

        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // MARK: File menu
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(
            withTitle: "Close Window",
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // MARK: Edit menu
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // MARK: Window menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(
            withTitle: "Minimize",
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        windowMenu.addItem(
            withTitle: "Zoom",
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        )
        if actions.togglePinCirclePosition != nil
            || actions.resetCirclePosition != nil
            || actions.resetPillPosition != nil
            || actions.togglePinIndicatorToThisScreen != nil {
            windowMenu.addItem(.separator())
            if let pinScreenSelector = actions.togglePinIndicatorToThisScreen {
                let pinScreenItem = NSMenuItem(
                    title: "Pin Indicator to This Screen",
                    action: pinScreenSelector,
                    keyEquivalent: ""
                )
                pinScreenItem.target = actions.target
                windowMenu.addItem(pinScreenItem)

                let indicatorDisplayItem = NSMenuItem(
                    title: "Indicator Display",
                    action: nil,
                    keyEquivalent: ""
                )
                indicatorDisplayItem.identifier = Self.indicatorDisplayMenuItemIdentifier
                indicatorDisplayItem.submenu = NSMenu(title: "Indicator Display")
                windowMenu.addItem(indicatorDisplayItem)
            }
            if let togglePinSelector = actions.togglePinCirclePosition {
                let pinItem = NSMenuItem(
                    title: "Pin Circle Position",
                    action: togglePinSelector,
                    keyEquivalent: ""
                )
                pinItem.target = actions.target
                windowMenu.addItem(pinItem)
            }
            if let resetSelector = actions.resetCirclePosition {
                let resetItem = NSMenuItem(
                    title: "Reset Circle Position",
                    action: resetSelector,
                    keyEquivalent: ""
                )
                resetItem.target = actions.target
                windowMenu.addItem(resetItem)
            }
            if let resetPillPosition = actions.resetPillPosition {
                let resetPillItem = NSMenuItem(
                    title: "Reset Pill Position",
                    action: resetPillPosition,
                    keyEquivalent: ""
                )
                resetPillItem.target = actions.target
                windowMenu.addItem(resetPillItem)
            }
        }
        windowMenu.addItem(.separator())
        let bringAllItem = NSMenuItem(
            title: "Bring All to Front",
            action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: ""
        )
        bringAllItem.target = NSApp
        windowMenu.addItem(bringAllItem)
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        // MARK: Help menu
        let helpMenuItem = NSMenuItem()
        let helpMenu = NSMenu(title: "Help")
        let supportItem = NSMenuItem(
            title: "\(appName) Help & Support",
            action: actions.openSupport,
            keyEquivalent: ""
        )
        supportItem.target = actions.target
        helpMenu.addItem(supportItem)

        let exportDiagnosticsItem = NSMenuItem(
            title: "Export Diagnostic Report…",
            action: actions.exportDiagnosticReport,
            keyEquivalent: ""
        )
        exportDiagnosticsItem.target = actions.target
        helpMenu.addItem(exportDiagnosticsItem)

        helpMenuItem.submenu = helpMenu
        mainMenu.addItem(helpMenuItem)

        return BuiltMenus(
            mainMenu: mainMenu,
            windowsMenu: windowMenu,
            helpMenu: helpMenu
        )
    }
}
