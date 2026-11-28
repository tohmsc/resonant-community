import AppKit
import SwiftUI

@MainActor
final class SettingsWindowController {

    static let windowFrameAutosaveName = "ResonantMainWindow"

    private var window: NSWindow?
    private lazy var webMainWindow = WebMainWindowController()

    func show(appState: AppState, selectedTab: SettingsTab = .home) {
        // The new web main window replaces Home when enabled; every other tab
        // still opens here until the web UI has it.
        if selectedTab == .home, WebMainWindow.isEnabled {
            webMainWindow.openLegacyTab = { [weak self, weak appState] tab in
                guard let self, let appState else { return }
                self.showLegacy(appState: appState, selectedTab: tab)
            }
            webMainWindow.show(appState: appState)
            return
        }
        showLegacy(appState: appState, selectedTab: selectedTab)
    }

    private func showLegacy(appState: AppState, selectedTab: SettingsTab) {
        if let existing = window {
            // Assigning `selectedSettingsTab` always clears the "Back to …"
            // target, so skip the write when the tab is already selected.
            if appState.selectedSettingsTab != selectedTab {
                appState.selectedSettingsTab = selectedTab
            }
            appState.isShowingSettings = selectedTab.isSettingsTab
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate()
            refreshAudioDevicesSoon(appState: appState)
            return
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 860),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Resonant"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.tabbingMode = .disallowed
        win.minSize = CGSize(width: LayoutTier.windowMinWidth, height: 600)
        win.center()
        win.setFrameAutosaveName(Self.windowFrameAutosaveName)
        win.isReleasedWhenClosed = false

        win.contentView = makeHostingView(appState: appState)

        window = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate()
        refreshAudioDevicesSoon(appState: appState)
    }

    func close() {
        window?.close()
        webMainWindow.close()
    }

    func miniaturize() {
        guard let window else { return }
        if !window.isMiniaturized {
            window.miniaturize(nil)
        }
    }

    // MARK: - Hosting View

    private func makeHostingView(appState: AppState) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: AnyView(SettingsView().environment(appState).tint(SettingsPalette.accent)))
        // Prevent SwiftUI from auto-resizing the window via updateAnimatedWindowSize,
        // which causes a re-entrant layout crash (SIGABRT) when display configuration
        // changes (e.g. clamshell mode, monitor connect/disconnect).
        host.sizingOptions = []
        return host
    }

    private func refreshAudioDevicesSoon(appState: AppState) {
        Task { @MainActor in
            await Task.yield()
            await appState.audioInputDeviceManager.refresh()
        }
    }
}
