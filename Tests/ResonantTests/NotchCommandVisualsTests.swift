import AppKit
import Observation
import os
import XCTest
@testable import Resonant

final class NotchCommandVisualsTests: XCTestCase {
    func testCommandModeHasAgentBadgeTheme() {
        let theme = originalModeTheme(for: "command")

        XCTAssertEqual(theme?.iconName, "point.3.connected.trianglepath.dotted")
        XCTAssertNotNil(theme)
    }

    @MainActor
    func testCommandListeningExposesAudioLevel() {
        let coordinator = NotchCoordinator()

        coordinator.setState(.command(stage: .listening(level: 0.42, elapsed: 1.5)))

        XCTAssertEqual(coordinator.audioLevel, 0.42, accuracy: 0.001)
        XCTAssertEqual(coordinator.recordingElapsed, 1.5, accuracy: 0.001)
    }

    @MainActor
    func testCommandThinkingExposesAgentStatus() {
        let coordinator = NotchCoordinator()

        coordinator.setState(.command(stage: .thinking(status: "Running agent command...")))

        XCTAssertTrue(coordinator.isCommandThinking)
        XCTAssertEqual(coordinator.modeLabel, "Running agent command...")
        XCTAssertGreaterThan(coordinator.preferredSize(for: .notch).height, currentClosedNotchSize().height)
    }

    @MainActor
    func testCommandActionPresentationUsesCompactStatusRow() {
        let coordinator = NotchCoordinator()
        let closedHeight = currentClosedNotchSize().height

        coordinator.setState(.command(stage: .listening(level: 0.2, elapsed: 0.4)))
        let listeningHeight = coordinator.preferredSize(for: .notch).height

        coordinator.setState(.command(stage: .thinking(status: "Running agent command...")))
        let actionHeight = coordinator.preferredSize(for: .notch).height

        XCTAssertEqual(listeningHeight, closedHeight + NotchSizes.minimalTextRowHeight, accuracy: 0.001)
        XCTAssertEqual(actionHeight, closedHeight + NotchSizes.minimalTextRowHeight, accuracy: 0.001)
    }

    @MainActor
    func testCommandFollowUpExposesStatusAndAudioLevel() {
        let coordinator = NotchCoordinator()

        coordinator.setState(.command(stage: .awaitingFollowUp(
            level: 0.31,
            elapsed: 2.0,
            status: "Listening for follow-up..."
        )))

        XCTAssertEqual(coordinator.modeLabel, "Listening for follow-up...")
        XCTAssertEqual(coordinator.audioLevel, 0.31, accuracy: 0.001)
        XCTAssertEqual(coordinator.recordingElapsed, 2.0, accuracy: 0.001)
    }

    @MainActor
    func testPasteSuccessStaysInsideClosedNotch() {
        let coordinator = NotchCoordinator()
        let closedHeight = currentClosedNotchSize().height

        coordinator.showDone("Pasted!")

        XCTAssertEqual(
            coordinator.preferredSize(for: .notch).height,
            closedHeight - 4,
            accuracy: 0.001
        )
        XCTAssertEqual(
            coordinator.preferredSize(for: .notch).width,
            currentClosedNotchSize().width,
            accuracy: 0.001
        )
    }

    @MainActor
    func testLocalModelReadyShowsTextBelowNotchAtCompactWidth() {
        let coordinator = NotchCoordinator()
        let closedSize = currentClosedNotchSize()

        coordinator.showDone("Local model ready")

        XCTAssertEqual(
            coordinator.preferredSize(for: .notch).height,
            closedSize.height + NotchSizes.minimalTextRowHeight,
            accuracy: 0.001
        )
        XCTAssertEqual(
            coordinator.preferredSize(for: .notch).width,
            NotchSizes.minimalStripWidth(for: closedSize),
            accuracy: 0.001
        )
        XCTAssertLessThan(coordinator.preferredSize(for: .notch).width, 460)
    }

    @MainActor
    func testTextBearingMinimalStatesReserveBelowNotchRow() {
        let coordinator = NotchCoordinator()
        let closedHeight = currentClosedNotchSize().height

        // The meeting ears stay inside the menu bar: no text row below the notch.
        coordinator.isMeetingRecording = true
        XCTAssertEqual(
            coordinator.preferredSize(for: .notch).height,
            closedHeight + 1,
            accuracy: 0.001
        )
        XCTAssertEqual(
            coordinator.preferredSize(for: .notch).width,
            NotchSizes.meetingStripSize(for: currentClosedNotchSize()).width,
            accuracy: 0.001
        )

        coordinator.isMeetingRecording = false
        coordinator.setState(.hotMic(level: 0.2, liveText: "captured hot mic text"))
        XCTAssertEqual(
            coordinator.preferredSize(for: .notch).height,
            closedHeight + NotchSizes.minimalTextRowHeight,
            accuracy: 0.001
        )
        XCTAssertGreaterThanOrEqual(coordinator.preferredSize(for: .notch).width, 460)
    }

    @MainActor
    func testAudioLevelTicksDoNotInvalidateStructuralSizeOrModeLabel() async {
        let coordinator = NotchCoordinator()
        coordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
        coordinator.setState(.recording(mode: .dictation, level: 0.1, elapsed: 0))
        await Task.yield()

        let sizeInvalidations = OSAllocatedUnfairLock(initialState: 0)
        let modeInvalidations = OSAllocatedUnfairLock(initialState: 0)
        let sizeNeedsArm = OSAllocatedUnfairLock(initialState: true)
        let modeNeedsArm = OSAllocatedUnfairLock(initialState: true)

        func rearm() {
            if sizeNeedsArm.withLock({ let v = $0; $0 = false; return v }) {
                withObservationTracking {
                    _ = coordinator.preferredSize(for: .notch)
                } onChange: {
                    sizeInvalidations.withLock { $0 += 1 }
                    sizeNeedsArm.withLock { $0 = true }
                }
            }
            if modeNeedsArm.withLock({ let v = $0; $0 = false; return v }) {
                withObservationTracking {
                    _ = coordinator.modeLabel
                } onChange: {
                    modeInvalidations.withLock { $0 += 1 }
                    modeNeedsArm.withLock { $0 = true }
                }
            }
        }

        rearm()
        for tick in 1...200 {
            let level = Float(tick % 20) * 0.045 + 0.05
            let elapsed = Double(tick) * 0.05
            coordinator.setState(.recording(mode: .dictation, level: level, elapsed: elapsed))
            await Task.yield()
            rearm()
        }

        XCTAssertEqual(sizeInvalidations.withLock { $0 }, 0)
        XCTAssertEqual(modeInvalidations.withLock { $0 }, 0)
        XCTAssertEqual(coordinator.liveMeter.audioLevel, Float(200 % 20) * 0.045 + 0.05, accuracy: 0.001)
        XCTAssertEqual(coordinator.audioLevel, Float(200 % 20) * 0.045 + 0.05, accuracy: 0.001)
        XCTAssertEqual(coordinator.recordingElapsed, 10.0, accuracy: 0.001)

        coordinator.setState(.processing(progress: 0.5, stage: "Transcribing…"))
        await Task.yield()

        XCTAssertGreaterThanOrEqual(sizeInvalidations.withLock { $0 }, 0)
        XCTAssertGreaterThanOrEqual(modeInvalidations.withLock { $0 }, 1)

        coordinator.setState(.idle)
        await Task.yield()

        XCTAssertGreaterThanOrEqual(sizeInvalidations.withLock { $0 }, 1)
    }

    @MainActor
    func testNotchAppMetadataCacheCachesAndBoundsEntries() {
        var urlLookups = 0
        var iconLookups = 0
        var nameLookups = 0
        let sampleImage = NSImage(size: NSSize(width: 16, height: 16))
        let cache = NotchAppMetadataCache(
            capacity: 2,
            providers: NotchAppMetadataCache.Providers(
                applicationURL: { bundleId in
                    urlLookups += 1
                    return URL(fileURLWithPath: "/Applications/\(bundleId).app")
                },
                iconForPath: { _ in
                    iconLookups += 1
                    return sampleImage
                },
                displayNameForURL: { url in
                    nameLookups += 1
                    return url.deletingPathExtension().lastPathComponent
                }
            )
        )

        XCTAssertNotNil(cache.icon(forBundleId: "com.example.a"))
        XCTAssertNotNil(cache.icon(forBundleId: "com.example.a"))
        XCTAssertEqual(cache.displayName(forBundleId: "com.example.a"), "com.example.a")
        XCTAssertEqual(cache.displayName(forBundleId: "com.example.a"), "com.example.a")
        XCTAssertEqual(urlLookups, 1)
        XCTAssertEqual(iconLookups, 1)
        XCTAssertEqual(nameLookups, 1)

        _ = cache.displayName(forBundleId: "com.example.b")
        // Access 'a' to promote it ahead of 'b' before inserting 'c'.
        _ = cache.displayName(forBundleId: "com.example.a")
        _ = cache.displayName(forBundleId: "com.example.c")
        XCTAssertEqual(urlLookups, 3)

        // 'a' and 'c' stay cached; 'b' was evicted.
        _ = cache.displayName(forBundleId: "com.example.a")
        XCTAssertEqual(urlLookups, 3)
        _ = cache.displayName(forBundleId: "com.example.b")
        XCTAssertEqual(urlLookups, 4)
    }

    @MainActor
    func testReissuingTimedNoticeAsPersistentCancelsPreviousAutoDismiss() async {
        let coordinator = NotchCoordinator()
        coordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
        let notice = NotchOverlayState.Notice(title: "Local model", detail: "Ready", icon: "hourglass")

        coordinator.showNotice(notice, timeout: .milliseconds(50))
        coordinator.setState(.notice(notice))

        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(coordinator.state, .notice(notice))
    }

    @MainActor
    func testNotchAppMetadataCacheExpiresNegativeAndPositiveEntries() {
        var clockNow = ContinuousClock.now
        var urlLookups = 0
        var availableApps: [String: URL] = [:]
        let cache = NotchAppMetadataCache(
            capacity: 4,
            positiveTTL: .seconds(60),
            negativeTTL: .seconds(10),
            providers: NotchAppMetadataCache.Providers(
                applicationURL: { bundleId in
                    urlLookups += 1
                    return availableApps[bundleId]
                },
                iconForPath: { _ in NSImage(size: NSSize(width: 16, height: 16)) },
                displayNameForURL: { url in url.deletingPathExtension().lastPathComponent }
            ),
            now: { clockNow }
        )

        // Negative miss stays cached briefly, then expires and discovers the newly installed app.
        XCTAssertNil(cache.displayName(forBundleId: "com.example.new"))
        clockNow = clockNow.advanced(by: .seconds(5))
        availableApps["com.example.new"] = URL(fileURLWithPath: "/Applications/NewApp.app")
        XCTAssertNil(cache.displayName(forBundleId: "com.example.new"))
        XCTAssertEqual(urlLookups, 1)

        clockNow = clockNow.advanced(by: .seconds(6))
        XCTAssertEqual(cache.displayName(forBundleId: "com.example.new"), "NewApp")
        XCTAssertEqual(urlLookups, 2)

        // Positive entry revalidates after positiveTTL even if touched in between.
        clockNow = clockNow.advanced(by: .seconds(30))
        XCTAssertEqual(cache.displayName(forBundleId: "com.example.new"), "NewApp")
        XCTAssertEqual(urlLookups, 2)

        availableApps["com.example.new"] = URL(fileURLWithPath: "/Applications/RenamedApp.app")
        clockNow = clockNow.advanced(by: .seconds(31))
        XCTAssertEqual(cache.displayName(forBundleId: "com.example.new"), "RenamedApp")
        XCTAssertEqual(urlLookups, 3)
    }
}
