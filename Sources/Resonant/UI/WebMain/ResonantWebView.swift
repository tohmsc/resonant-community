import AppKit
import WebKit

/// WKWebView host for Resonant's bundled UI surfaces.
///
/// Strips browser-style navigation and page chrome items (`Reload`, `Back`,
/// `Forward`, link/image/media/share actions, and in release builds `Inspect
/// Element`) while preserving native editing, spelling, Look Up, Translate,
/// and speech items for inputs and selected text.
open class ResonantWebView: WKWebView {

    #if DEBUG
    static let defaultAllowInspector = true
    #else
    static let defaultAllowInspector = false
    #endif

    /// Controls whether `Inspect Element` is kept in the filtered menu.
    /// Defaults to `true` in `DEBUG` builds and `false` in release builds.
    var allowInspector: Bool = ResonantWebView.defaultAllowInspector

    open override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        let prefsInspector = (configuration.preferences.value(forKey: "developerExtrasEnabled") as? Bool) ?? true
        Self.filterContextMenu(menu, allowInspector: allowInspector && prefsInspector)
    }

    private static let blockedIdentifiers: Set<String> = [
        "WKMenuItemIdentifierReload",
        "WKMenuItemIdentifierGoBack",
        "WKMenuItemIdentifierGoForward",
        "WKMenuItemIdentifierStop",
        "WKMenuItemIdentifierOpenLink",
        "WKMenuItemIdentifierOpenLinkInNewWindow",
        "WKMenuItemIdentifierDownloadLinkedFile",
        "WKMenuItemIdentifierCopyLink",
        "WKMenuItemIdentifierCopyLinkWithHighlight",
        "WKMenuItemIdentifierOpenImageInNewWindow",
        "WKMenuItemIdentifierDownloadImage",
        "WKMenuItemIdentifierCopyImage",
        "WKMenuItemIdentifierCopyImageURL",
        "WKMenuItemIdentifierRevealImage",
        "WKMenuItemIdentifierCopySubject",
        "WKMenuItemIdentifierOpenMediaInNewWindow",
        "WKMenuItemIdentifierDownloadMedia",
        "WKMenuItemIdentifierCopyMediaLink",
        "WKMenuItemIdentifierOpenFrameInNewWindow",
        "WKMenuItemIdentifierShareMenu",
    ]

    private static let inspectorIdentifier = "WKMenuItemIdentifierInspectElement"

    private static let blockedTitles: Set<String> = [
        "reload",
        "reload page",
        "back",
        "forward",
        "stop",
        "open link",
        "open link in new window",
        "download linked file",
        "copy link",
        "open image in new window",
        "download image",
        "copy image",
        "copy image address",
        "open frame in new window",
    ]

    /// Removes browser-chrome items from `menu` and collapses orphaned separators.
    @MainActor
    static func filterContextMenu(_ menu: NSMenu, allowInspector: Bool) {
        for item in menu.items.reversed() {
            if shouldRemove(item, allowInspector: allowInspector) {
                menu.removeItem(item)
            }
        }
        collapseSeparators(in: menu)
    }

    @MainActor
    private static func shouldRemove(_ item: NSMenuItem, allowInspector: Bool) -> Bool {
        if item.isSeparatorItem {
            return false
        }
        let identifier = item.identifier?.rawValue ?? ""
        if blockedIdentifiers.contains(identifier) {
            return true
        }
        let normalizedTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !allowInspector && (identifier == inspectorIdentifier || normalizedTitle == "inspect element") {
            return true
        }
        if identifier.isEmpty || identifier.hasPrefix("WKMenuItemIdentifier") {
            if blockedTitles.contains(normalizedTitle) {
                return true
            }
        }
        return false
    }

    @MainActor
    private static func collapseSeparators(in menu: NSMenu) {
        var index = menu.items.count - 1
        while index >= 0 {
            if menu.items[index].isSeparatorItem {
                let isTrailing = index == menu.items.count - 1
                let isLeading = index == 0
                let prevIsSeparator = index > 0 && menu.items[index - 1].isSeparatorItem
                if isTrailing || isLeading || prevIsSeparator {
                    menu.removeItem(at: index)
                }
            }
            index -= 1
        }
    }
}
