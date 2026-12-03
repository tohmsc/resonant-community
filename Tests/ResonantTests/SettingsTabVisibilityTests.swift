import XCTest
@testable import Resonant

final class SettingsTabVisibilityTests: XCTestCase {
    func testSettingsSidebarUsesDailyDriverTabs() {
        let visibleTabs = SettingsTab.settingsSections.flatMap(\.tabs)

        XCTAssertTrue(visibleTabs.contains(.account))
        XCTAssertTrue(visibleTabs.contains(.pro))
        XCTAssertTrue(visibleTabs.contains(.dictation))
        XCTAssertTrue(visibleTabs.contains(.writing))
        XCTAssertTrue(visibleTabs.contains(.dictionary))
        XCTAssertTrue(visibleTabs.contains(.smartLinks))
        XCTAssertTrue(visibleTabs.contains(.meetingSettings))
        XCTAssertEqual(visibleTabs.contains(.personalization), SettingsTab.personalization.isAvailable)
        XCTAssertTrue(visibleTabs.contains(.workspace))
        XCTAssertTrue(visibleTabs.contains(.appearance))
        XCTAssertTrue(visibleTabs.contains(.advanced))

        XCTAssertFalse(visibleTabs.contains(.models))
        XCTAssertFalse(visibleTabs.contains(.mcpServer))
        XCTAssertFalse(visibleTabs.contains(.apiCli))
        XCTAssertFalse(visibleTabs.contains(.progression))

        XCTAssertTrue(SettingsTab.dictation.isSettingsSidebarTab)
        XCTAssertTrue(SettingsTab.writing.isSettingsSidebarTab)
        XCTAssertTrue(SettingsTab.dictionary.isSettingsSidebarTab)
        XCTAssertTrue(SettingsTab.smartLinks.isSettingsSidebarTab)
        XCTAssertEqual(SettingsTab.personalization.isSettingsSidebarTab, SettingsTab.personalization.isAvailable)
        XCTAssertFalse(SettingsTab.models.isSettingsSidebarTab)
    }

    func testSettingsSectionsAreAlphabetized() {
        let sections = Dictionary(uniqueKeysWithValues: SettingsTab.settingsSections.compactMap { section in
            section.label.map { ($0, section.tabs.map(\.displayName)) }
        })

        XCTAssertEqual(sections["General"], ["Account", "Appearance", "Subscription"])
        XCTAssertEqual(
            sections["Use"],
            ["Dictation", "Dictionary", "Meetings", "Smart Links", "Writing"]
        )
    }

    func testPersonalizationTabIsHiddenInReleaseAndProductionEnvironments() {
        XCTAssertFalse(SettingsTab.personalization.isAvailable(isDebugBuild: false, environment: .production))
        XCTAssertFalse(SettingsTab.personalization.isAvailable(isDebugBuild: false, environment: .development))
        XCTAssertFalse(SettingsTab.personalization.isAvailable(isDebugBuild: true, environment: .production))
        XCTAssertTrue(SettingsTab.personalization.isAvailable(isDebugBuild: true, environment: .development))

        let releaseTabs = SettingsTab.settingsSections(isDebugBuild: false, environment: .production).flatMap(\.tabs)
        XCTAssertFalse(releaseTabs.contains(.personalization))

        let prodDebugTabs = SettingsTab.settingsSections(isDebugBuild: true, environment: .production).flatMap(\.tabs)
        XCTAssertFalse(prodDebugTabs.contains(.personalization))

        let devDebugSections = Dictionary(
            uniqueKeysWithValues: SettingsTab.settingsSections(isDebugBuild: true, environment: .development)
                .compactMap { section in section.label.map { ($0, section.tabs) } }
        )
        XCTAssertFalse(devDebugSections["Use"]?.contains(.personalization) ?? false)
        XCTAssertTrue(devDebugSections["Developer"]?.contains(.personalization) ?? false)
    }

    func testAdvancedTabsHaveWebRoutes() {
        XCTAssertEqual(SettingsTab.dictionary.webRoute.screen, "vocabulary")
        XCTAssertEqual(SettingsTab.smartLinks.webRoute, WebNavigationRoute(screen: "settings", section: "writing", anchor: "smart-links"))
        XCTAssertEqual(SettingsTab.models.webRoute, WebNavigationRoute(screen: "settings", section: "models"))
        XCTAssertEqual(SettingsTab.mcpServer.webRoute.screen, "ai-apps")
        XCTAssertEqual(SettingsTab.apiCli.webRoute, WebNavigationRoute(screen: "settings", section: "privacy"))
        XCTAssertEqual(SettingsTab.personalization.webRoute, WebNavigationRoute(screen: "settings", section: "writing", anchor: "personalization"))
    }

    func testDispatchSettingsAreHiddenWhenFeatureIsNotVisible() {
        XCTAssertFalse(AppFeatureVisibility.dispatch)
        XCTAssertFalse(SettingsTab.dispatchDebug.isAvailable)
        XCTAssertFalse(SettingsTab.settingsSections.flatMap(\.tabs).contains(.dispatchDebug))
    }

    func testCloudSyncSettingsAreHiddenWhenFeatureIsNotVisible() {
        XCTAssertFalse(AppFeatureVisibility.cloudSync)
        XCTAssertFalse(ProFeature.all.map(\.id).contains("cloud_sync"))
    }

}
