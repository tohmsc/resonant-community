import SwiftUI

@main
struct ResonantMobileApp: App {
    @State private var store: MobileMeetingStore
    @State private var syncController: MobileSyncController
    @State private var calendarService = MobileCalendarService()
    @State private var locationService = MobileLocationService()
    @State private var audioRecorder = MobileAudioRecorder()
    @State private var warmDictationManager = WarmDictationSessionManager()
    @State private var showingWarmReadySheet = false

    init() {
        let meetingStore = MobileMeetingStore()
        _store = State(initialValue: meetingStore)
        _syncController = State(initialValue: MobileSyncController(store: meetingStore))
    }

    var body: some Scene {
        WindowGroup {
            ContentView(
                store: store,
                syncController: syncController,
                calendarService: calendarService,
                locationService: locationService,
                audioRecorder: audioRecorder,
                warmDictationManager: warmDictationManager,
                showingWarmReadySheet: $showingWarmReadySheet
            )
            .onOpenURL { url in
                handleDeepLink(url)
            }
        }
    }

    private func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == SharedDictationConstants.urlScheme else { return }
        let host = url.host?.lowercased() ?? ""
        let path = url.path.lowercased()
        if host == "dictate" && (path == "/warm" || path.isEmpty) {
            showingWarmReadySheet = true
            Task { @MainActor in
                _ = await warmDictationManager.activateWarmSession(startListeningImmediately: true)
            }
        }
    }
}
