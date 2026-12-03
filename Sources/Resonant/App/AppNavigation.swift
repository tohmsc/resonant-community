import Foundation

/// Navigation destination inside the main WebUI window.
struct WebNavigationRoute: Encodable, Equatable, Sendable {
    let screen: String
    var section: String? = nil
    var itemId: String? = nil
    var anchor: String? = nil

    static let home = WebNavigationRoute(screen: "home")
    static let meetings = WebNavigationRoute(screen: "meetings")
    static let people = WebNavigationRoute(screen: "people")
    static let vault = WebNavigationRoute(screen: "vault")
    static let insights = WebNavigationRoute(screen: "insights")
    static let aiApps = WebNavigationRoute(screen: "ai-apps")
    static let vocabulary = WebNavigationRoute(screen: "vocabulary")
}

/// Logical destinations for menus, commands, shortcuts, and deep links.
/// Mapped directly to WebUI routes via `webRoute`.
enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    // Main
    case home        = "Home"
    case space       = "Space"
    case meetings    = "Meetings"
    case people      = "People"
    case insights    = "Insights"
    case journal     = "Journal"
    // Settings — General
    case account          = "Account"
    case pro              = "Pro"
    // Settings — Capture
    case dictation        = "Dictation"
    case writing          = "Writing"
    case dictionary       = "Dictionary"
    case smartLinks       = "Smart Links"
    case personalization  = "Personalization"
    // Settings — Meetings
    case meetingSettings  = "MeetingSettings"
    case meetingAdvanced  = "MeetingAdvanced"
    case models           = "Models"
    // Settings — Workspace
    case workspace             = "Workspace"
    case workspaceCloud        = "WorkspaceCloud"
    case workspaceExcludedApps = "WorkspaceExcludedApps"
    case mcpServer             = "MCP Server"
    case apiCli                = "API"
    case advanced              = "Advanced"
    case dispatchDebug         = "Dispatch Debug"
    // Settings — Display
    case appearance  = "Appearance"
    case progression = "Progression"
    case support     = "Help & Support"

    var id: String { rawValue }

    var isSettingsTab: Bool {
        switch self {
        case .home, .space, .meetings, .people, .insights, .journal, .support:
            false
        default:
            true
        }
    }

    static let mainTabs: [SettingsTab] = [.home, .meetings, .people, .space]

    static func settingsSections(
        isDebugBuild: Bool,
        environment: AppEnvironment
    ) -> [(label: String?, tabs: [SettingsTab])] {
        var sections: [(label: String?, tabs: [SettingsTab])] = [
            ("General",   [.account, .appearance, .pro]),
            ("Use",       [.dictation, .dictionary, .meetingSettings, .smartLinks, .writing]),
            ("Privacy",   [.workspace]),
            ("Advanced",  [.advanced]),
        ]
        if isDebugBuild {
            var developerTabs: [SettingsTab] = []
            if AppFeatureVisibility.dispatch {
                developerTabs.append(.dispatchDebug)
            }
            developerTabs.append(.personalization)
            sections.append(("Developer", developerTabs))
        }

        return sections
            .map { section in
                (section.label, section.tabs.filter {
                    $0.isAvailable(isDebugBuild: isDebugBuild, environment: environment)
                })
            }
            .filter { !$0.tabs.isEmpty }
    }

    static var settingsSections: [(label: String?, tabs: [SettingsTab])] {
        #if DEBUG
        settingsSections(isDebugBuild: true, environment: AppRuntime.appEnvironment)
        #else
        settingsSections(isDebugBuild: false, environment: AppRuntime.appEnvironment)
        #endif
    }

    static var settingsSidebarTabs: [SettingsTab] {
        settingsSections.flatMap(\.tabs)
    }

    var parentSettingsTab: SettingsTab? {
        switch self {
        case .meetingAdvanced: .meetingSettings
        case .workspaceCloud, .workspaceExcludedApps: .workspace
        default: nil
        }
    }

    var isSettingsSidebarTab: Bool {
        Self.settingsSidebarTabs.contains(self)
    }

    func isAvailable(
        isDebugBuild: Bool,
        environment: AppEnvironment
    ) -> Bool {
        switch self {
        case .dispatchDebug:
            isDebugBuild && AppFeatureVisibility.dispatch && environment == .development
        case .personalization:
            isDebugBuild && environment == .development
        default:
            true
        }
    }

    var isAvailable: Bool {
        #if DEBUG
        isAvailable(isDebugBuild: true, environment: AppRuntime.appEnvironment)
        #else
        isAvailable(isDebugBuild: false, environment: AppRuntime.appEnvironment)
        #endif
    }

    var displayName: String {
        switch self {
        case .space:                 "Vault"
        case .meetingSettings:       "Meetings"
        case .meetingAdvanced:       "Meeting advanced"
        case .models:                "Models & Language"
        case .workspace:             "Privacy"
        case .workspaceCloud:        "Cloud Sync"
        case .workspaceExcludedApps: "Excluded apps"
        case .mcpServer:             "MCP Server"
        case .apiCli:                "Local API"
        case .pro:                   "Subscription"
        case .dispatchDebug:         "Dispatch"
        default: rawValue
        }
    }

    var webRoute: WebNavigationRoute {
        switch self {
        case .home, .journal, .progression:
            WebNavigationRoute(screen: "home")
        case .meetings:
            WebNavigationRoute(screen: "meetings")
        case .people:
            WebNavigationRoute(screen: "people")
        case .space:
            WebNavigationRoute(screen: "vault")
        case .insights:
            WebNavigationRoute(screen: "insights")
        case .dictionary:
            WebNavigationRoute(screen: "vocabulary")
        case .mcpServer:
            WebNavigationRoute(screen: "ai-apps")
        case .appearance, .advanced:
            WebNavigationRoute(screen: "settings", section: "general")
        case .dictation:
            WebNavigationRoute(screen: "settings", section: "dictation")
        case .writing, .smartLinks, .personalization:
            WebNavigationRoute(screen: "settings", section: "writing", anchor: self == .smartLinks ? "smart-links" : (self == .personalization ? "personalization" : nil))
        case .meetingSettings, .meetingAdvanced:
            WebNavigationRoute(screen: "settings", section: "meetings")
        case .models:
            WebNavigationRoute(screen: "settings", section: "models")
        case .workspace, .workspaceCloud, .workspaceExcludedApps, .apiCli, .dispatchDebug:
            WebNavigationRoute(screen: "settings", section: "privacy")
        case .account, .pro, .support:
            WebNavigationRoute(screen: "settings", section: "backup")
        }
    }
}
