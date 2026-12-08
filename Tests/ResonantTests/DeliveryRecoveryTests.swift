import AppKit
import SwiftData
import XCTest
@testable import Resonant

@MainActor
final class DeliveryRecoveryTests: XCTestCase {
    private func withPasteboard(_ body: (NSPasteboard) async throws -> Void) async rethrows {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try await body(board)
    }

    private func deliver(_ manager: PasteManager, copy: Bool = false, mode: PasteDeliveryMode = .automatic, autoSend: Bool = false) async -> PasteManager.DeliveryOutcome {
        await manager.deliverWithOutcome(
            text: "Recovered words", copyToClipboard: copy, autoPaste: true,
            autoSend: autoSend, targetApplication: nil, deliveryMode: mode,
            deliveryTarget: .init(application: nil, window: nil, field: nil, focus: .unknown, windowTitle: nil, browserURL: nil)
        )
    }

    func testCopySettingAppliesToSuccessfulAccessibilityAndDirectTyping() async {
        for mode in [PasteDeliveryMode.accessibility, .directTyping, .clipboard, .automatic] {
            await withPasteboard { board in
                board.setString("previous clipboard", forType: .string)
                let manager = PasteManager(pasteboard: board) { _, _ in
                    .init(delivered: true, receipt: nil, verification: .verified)
                }
                let result = await deliver(manager, copy: true, mode: mode)
                XCTAssertTrue(result.copiedToClipboard, "\(mode)")
                XCTAssertEqual(board.string(forType: .string), "Recovered words")
                XCTAssertFalse(PasteManager.hasTransientPasteboardMarker(board))
            }
        }
    }

    func testUnconfirmedDispatchKeepsBackupAcrossBrowserTerminalAndEditorProfiles() async {
        let bundles = ["com.google.Chrome", "com.brave.Browser", "com.apple.Safari", "org.mozilla.firefox",
                       "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
                       "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.conductor.app",
                       "com.anthropic.claudefordesktop", "notion.id", "com.cmuxterm.app",
                       "com.tinyspeck.slackmacgap", "com.openai.codex", "com.example.custom-editor"]
        for bundle in bundles {
            await withPasteboard { board in
                var attempts = 0
                let manager = PasteManager(pasteboard: board) { _, _ in
                    attempts += 1
                    return .init(delivered: true, receipt: nil, targetBundleIdentifier: bundle, verification: .unverified)
                }
                let mode: PasteDeliveryMode = TextInputTargetProfile(bundleID: bundle).prefersDirectTyping ? .directTyping : .automatic
                let result = await deliver(manager, mode: mode)
                XCTAssertEqual(attempts, 1, "Never retry an unconfirmed insertion in \(bundle)")
                XCTAssertEqual(result.verification, .unverified)
                XCTAssertTrue(result.copiedToClipboard, bundle)
                XCTAssertEqual(board.string(forType: .string), "Recovered words")
                XCTAssertFalse(PasteManager.hasTransientPasteboardMarker(board))
            }
        }
    }

    func testOnlyTargetsThatOfferNoReadbackAreUnverifiable() {
        for reason in DeliveryUnconfirmedReason.allCases {
            let expected: DeliveryVerification =
                reason == .targetBypassesReadback ? .unverifiable : .unverified
            XCTAssertEqual(reason.verification, expected, reason.rawValue)
            XCTAssertEqual(
                DeliveryRecoveryPolicy.verification(delivered: true, unconfirmedReason: reason), expected
            )
            XCTAssertEqual(
                DeliveryRecoveryPolicy.verification(delivered: false, unconfirmedReason: reason), .failed,
                "A delivery that did not dispatch is a failure whatever the target can report"
            )
        }
        XCTAssertEqual(DeliveryRecoveryPolicy.verification(delivered: true, unconfirmedReason: nil), .verified)
        XCTAssertEqual(DeliveryRecoveryPolicy.verification(delivered: false, unconfirmedReason: nil), .failed)
    }

    func testSelfTargetIsQuietOnlyUntilOnboardingIsComplete() {
        // Practice dictation with the onboarding window frontmost: no
        // "Paste unconfirmed" notice and no reminder for a first dictation.
        let practice = DeliveryRecoveryPolicy.verification(
            delivered: true, unconfirmedReason: .selfTarget, onboardingCompleted: false
        )
        XCTAssertEqual(practice, .unverifiable)
        XCTAssertFalse(practice.needsRecovery)
        XCTAssertTrue(practice.holdsRecoveryCopy)

        // Afterwards a dictation into Resonant's own window is unverified.
        let later = DeliveryRecoveryPolicy.verification(
            delivered: true, unconfirmedReason: .selfTarget, onboardingCompleted: true
        )
        XCTAssertEqual(later, .unverified)
        XCTAssertTrue(later.needsRecovery)
        XCTAssertEqual(DeliveryUnconfirmedReason.selfTarget.verification, .unverified)

        // Onboarding only quiets the self-target case.
        for reason in DeliveryUnconfirmedReason.allCases where reason != .selfTarget {
            XCTAssertEqual(
                DeliveryRecoveryPolicy.verification(
                    delivered: true, unconfirmedReason: reason, onboardingCompleted: false
                ),
                reason.verification, reason.rawValue
            )
        }
        XCTAssertEqual(
            DeliveryRecoveryPolicy.verification(
                delivered: false, unconfirmedReason: .selfTarget, onboardingCompleted: false
            ),
            .failed
        )
    }

    func testDeliveryOutcomeDerivesVerificationFromItsUnconfirmedReason() {
        let terminal = PasteManager.DeliveryOutcome(delivered: true, receipt: nil, unconfirmedReason: .targetBypassesReadback)
        XCTAssertEqual(terminal.verification, .unverifiable)
        XCTAssertEqual(terminal.unconfirmedReason, .targetBypassesReadback)
        XCTAssertTrue(terminal.delivered)

        let unchanged = PasteManager.DeliveryOutcome(delivered: true, receipt: nil, unconfirmedReason: .readbackUnchanged)
        XCTAssertEqual(unchanged.verification, .unverified)

        let failed = PasteManager.DeliveryOutcome(delivered: false, receipt: nil, unconfirmedReason: .targetBypassesReadback)
        XCTAssertEqual(failed.verification, .failed)
        XCTAssertNil(failed.unconfirmedReason)
    }

    func testUnverifiableDispatchIsNotARecoveryCaseButKeepsItsBackup() {
        XCTAssertFalse(DeliveryVerification.unverifiable.needsRecovery)
        XCTAssertTrue(DeliveryVerification.unverifiable.holdsRecoveryCopy)
        XCTAssertTrue(DeliveryVerification.unverifiable.isDispatchedWithoutConfirmation)
        XCTAssertTrue(DeliveryVerification.unverifiable.completesRecoveryPaste)
        XCTAssertTrue(DeliveryRecoveryPolicy.shouldKeepClipboard(copyRequested: false, verification: .unverifiable))

        XCTAssertTrue(DeliveryVerification.unverified.needsRecovery)
        XCTAssertTrue(DeliveryVerification.failed.needsRecovery)
        XCTAssertFalse(DeliveryVerification.unverified.completesRecoveryPaste)
        XCTAssertFalse(DeliveryVerification.failed.completesRecoveryPaste)
        XCTAssertFalse(DeliveryVerification.failed.isDispatchedWithoutConfirmation)
        XCTAssertFalse(DeliveryVerification.verified.holdsRecoveryCopy)
        XCTAssertFalse(DeliveryRecoveryPolicy.shouldKeepClipboard(copyRequested: false, verification: .verified))

        XCTAssertEqual(DeliveryVerification.historyLabel(for: "unverifiable"), "Pasted — this app can't confirm")
        XCTAssertEqual(DeliveryVerification.historyLabel(for: "unverified"), "Unconfirmed — transcript saved")
    }

    func testUnverifiableDispatchBorrowsClipboardAndReturnsItLikeAnyUnconfirmedPaste() async {
        await withPasteboard { board in
            board.setString("previous clipboard", forType: .string)
            let manager = PasteManager(pasteboard: board, recoveryClipboardHoldDuration: .milliseconds(40)) { _, _ in
                .init(delivered: true, receipt: nil, unconfirmedReason: .targetBypassesReadback)
            }
            let result = await deliver(manager)
            XCTAssertEqual(result.verification, .unverifiable)
            XCTAssertTrue(result.delivered)
            XCTAssertTrue(result.copiedToClipboard)
            XCTAssertEqual(board.string(forType: .string), "Recovered words")
            try? await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(board.string(forType: .string), "previous clipboard")
        }
    }

    func testConfirmedInsertionPreservesExistingClipboardWhenCopyIsOff() async {
        await withPasteboard { board in
            board.setString("previous clipboard", forType: .string)
            let manager = PasteManager(pasteboard: board) { _, _ in .init(delivered: true, receipt: nil) }
            let result = await deliver(manager)
            XCTAssertFalse(result.copiedToClipboard)
            XCTAssertEqual(board.string(forType: .string), "previous clipboard")
        }
    }

    func testUserCopyDuringFailedOrUnconfirmedDeliveryWins() async {
        for verification in [DeliveryVerification.failed, .unverified] {
            await withPasteboard { board in
                board.setString("previous clipboard", forType: .string)
                let manager = PasteManager(pasteboard: board) { _, _ in
                    board.clearContents()
                    board.setString("new user copy", forType: .string)
                    return .init(delivered: verification == .unverified, receipt: nil, verification: verification)
                }
                let result = await deliver(manager, copy: true)
                XCTAssertFalse(result.copiedToClipboard)
                XCTAssertEqual(board.string(forType: .string), "new user copy")
            }
        }
    }

    func testFailedDeliveryKeepsRecoveryCopyUntilNextDelivery() async {
        await withPasteboard { board in
            board.setString("previous clipboard", forType: .string)
            let manager = PasteManager(pasteboard: board, recoveryClipboardHoldDuration: .milliseconds(50)) { _, _ in
                .init(delivered: false, receipt: nil, verification: .failed)
            }
            let result = await deliver(manager)
            XCTAssertTrue(result.copiedToClipboard)
            try? await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(board.string(forType: .string), "Recovered words",
                           "Nothing landed, so ⌘V must keep pasting the dictation")
            XCTAssertTrue(manager.recoveryCopyIsOnClipboard)
            XCTAssertNil(manager.recoveryClipboardHoldRemaining, "An untimed hold names ⌘V, not a countdown")
            manager.endRecoveryClipboardHold()
            XCTAssertEqual(board.string(forType: .string), "previous clipboard")
        }
    }

    func testUnrequestedRecoveryCopyRevertsToPreviousClipboardWhenHoldEnds() async {
        await withPasteboard { board in
            board.setString("previous clipboard", forType: .string)
            let manager = PasteManager(pasteboard: board, recoveryClipboardHoldDuration: .milliseconds(50)) { _, _ in
                .init(delivered: true, receipt: nil, verification: .unverified)
            }
            let result = await deliver(manager)
            XCTAssertTrue(result.copiedToClipboard)
            XCTAssertEqual(board.string(forType: .string), "Recovered words")
            XCTAssertNotNil(manager.recoveryClipboardHoldRemaining)
            XCTAssertTrue(manager.recoveryCopyIsOnClipboard)
            try? await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(board.string(forType: .string), "previous clipboard")
            XCTAssertNil(manager.recoveryClipboardHoldRemaining)
            XCTAssertFalse(manager.recoveryCopyIsOnClipboard, "An expired copy must not prompt ⌘V")
        }
    }

    func testUnrequestedRecoveryCopyHoldsClipboardForAboutASecond() async {
        await withPasteboard { board in
            board.setString("previous clipboard", forType: .string)
            let manager = PasteManager(pasteboard: board) { _, _ in
                .init(delivered: true, receipt: nil, verification: .unverified)
            }
            _ = await deliver(manager)
            guard let remaining = manager.recoveryClipboardHoldRemaining else {
                return XCTFail("An unrequested recovery copy should hold the clipboard")
            }
            XCTAssertLessThanOrEqual(remaining, .seconds(1))
            XCTAssertGreaterThan(remaining, .milliseconds(500))
            manager.endRecoveryClipboardHold()
            XCTAssertEqual(board.string(forType: .string), "previous clipboard")
        }
    }

    func testPasteNearHoldDeadlineKeepsCopyThroughGrace() async {
        await withPasteboard { board in
            board.setString("previous clipboard", forType: .string)
            let manager = PasteManager(pasteboard: board, recoveryClipboardHoldDuration: .milliseconds(100)) { _, _ in
                .init(delivered: true, receipt: nil, verification: .unverified)
            }
            _ = await deliver(manager)
            manager.recoveryClipboardWasPasted()
            try? await Task.sleep(for: .milliseconds(250))
            XCTAssertEqual(board.string(forType: .string), "Recovered words",
                           "The original deadline must not revert the clipboard mid-paste")
            try? await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(board.string(forType: .string), "previous clipboard")
            XCTAssertNil(manager.recoveryClipboardHoldRemaining)
        }
    }

    func testRequestedCopyIsNotHeldOrReverted() async {
        await withPasteboard { board in
            board.setString("previous clipboard", forType: .string)
            let manager = PasteManager(pasteboard: board) { _, _ in
                .init(delivered: true, receipt: nil, verification: .unverified)
            }
            _ = await deliver(manager, copy: true)
            XCTAssertNil(manager.recoveryClipboardHoldRemaining)
            XCTAssertTrue(manager.recoveryCopyIsOnClipboard)
            manager.endRecoveryClipboardHold()
            XCTAssertEqual(board.string(forType: .string), "Recovered words")
        }
    }

    func testUserCopyDuringRecoveryHoldIsNotReverted() async {
        await withPasteboard { board in
            board.setString("previous clipboard", forType: .string)
            let manager = PasteManager(pasteboard: board) { _, _ in
                .init(delivered: false, receipt: nil, verification: .failed)
            }
            _ = await deliver(manager)
            board.clearContents()
            board.setString("new user copy", forType: .string)
            XCTAssertNil(manager.recoveryClipboardHoldRemaining)
            manager.endRecoveryClipboardHold()
            XCTAssertEqual(board.string(forType: .string), "new user copy")
        }
    }

    func testNextDeliveryRestoresPreviousClipboardBeforeItsOwnRecovery() async {
        await withPasteboard { board in
            board.setString("previous clipboard", forType: .string)
            var verifications: [DeliveryVerification] = [.failed, .failed]
            var clipboardSeenBySecondAttempt: String?
            let manager = PasteManager(pasteboard: board) { _, _ in
                if verifications.count == 1 { clipboardSeenBySecondAttempt = board.string(forType: .string) }
                let verification = verifications.removeFirst()
                return .init(delivered: false, receipt: nil, verification: verification)
            }
            _ = await deliver(manager)
            _ = await deliver(manager)
            XCTAssertEqual(clipboardSeenBySecondAttempt, "previous clipboard")
            manager.endRecoveryClipboardHold()
            XCTAssertEqual(board.string(forType: .string), "previous clipboard")
        }
    }

    func testMissingSpeechStopDestinationCopiesWithoutDispatching() async {
        await withPasteboard { board in
            let result = await deliver(PasteManager(pasteboard: board))
            XCTAssertFalse(result.delivered)
            XCTAssertEqual(result.verification, .failed)
            XCTAssertTrue(result.copiedToClipboard)
            XCTAssertEqual(board.string(forType: .string), "Recovered words")
        }
    }

    func testFailedSendRetainsCopyOfConfirmedInsertion() async {
        await withPasteboard { board in
            let manager = PasteManager(pasteboard: board) { _, _ in .init(delivered: true, sent: false, receipt: nil) }
            let result = await deliver(manager, autoSend: true)
            XCTAssertTrue(result.copiedToClipboard)
            XCTAssertFalse(result.sent)
        }
    }

    func testCancelledDeliveryDoesNotDispatchOrReplaceClipboard() async {
        await withPasteboard { board in
            board.setString("user copy", forType: .string)
            var attempts = 0
            let manager = PasteManager(pasteboard: board) { _, _ in
                attempts += 1
                return .init(delivered: false, receipt: nil)
            }
            let task = Task { await self.deliver(manager) }
            task.cancel()
            let result = await task.value
            XCTAssertEqual(attempts, 0)
            XCTAssertFalse(result.copiedToClipboard)
            XCTAssertEqual(board.string(forType: .string), "user copy")
        }
    }

    func testRecoveryCannotInterleaveClipboardTransactions() async {
        await withPasteboard { board in
            var attempts = 0
            var nestedResult: PasteManager.DeliveryOutcome?
            var manager: PasteManager!
            defer { manager = nil }
            manager = PasteManager(pasteboard: board) { _, _ in
                attempts += 1
                if attempts == 1 { nestedResult = await self.deliver(manager) }
                return .init(delivered: true, receipt: nil, verification: .unverified)
            }
            let result = await deliver(manager)
            XCTAssertEqual(attempts, 1)
            XCTAssertEqual(nestedResult?.delivered, false)
            XCTAssertEqual(nestedResult?.copiedToClipboard, false)
            XCTAssertTrue(result.copiedToClipboard)
            XCTAssertEqual(board.string(forType: .string), "Recovered words")
        }
    }

    func testCopyOnlyAndDisabledOutputDoNotClaimVerifiedInsertion() async {
        await withPasteboard { board in
            var attempts = 0
            let manager = PasteManager(pasteboard: board) { _, _ in
                attempts += 1
                return .init(delivered: true, receipt: nil)
            }
            for copy in [true, false] {
                let result = await manager.deliverWithOutcome(
                    text: "Saved text", copyToClipboard: copy, autoPaste: false,
                    autoSend: false, targetApplication: nil
                )
                XCTAssertEqual(result.verification, .notRequested)
                XCTAssertEqual(result.copiedToClipboard, copy)
            }
            XCTAssertEqual(attempts, 0)
        }
    }

    func testPendingAndCompletedHistoryWritesDoNotDuplicateFeedEntry() {
        let feed = FeedManager()
        let entry = DictationEntry.make(id: UUID(), text: "Saved first", wordCount: 2, duration: 1, mode: .dictation, date: Date())
        feed.record(entry)
        entry.text = "Completed delivery"
        entry.deliveryVerification = "unverified"
        feed.record(entry)
        XCTAssertEqual(feed.items.count, 1)
        XCTAssertEqual(feed.items.first?.id, entry.id)
        XCTAssertEqual(feed.items.first?.text, "Completed delivery")
    }

    func testPendingDictationOutsideRecentFeedStillOpensWithoutReplacingLatestDictation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DataStore(storeURLOverride: directory.appendingPathComponent("Recovery.store"))
        await store.setup()
        let context = try XCTUnwrap(store.context)
        let date = Date()
        for index in 0...200 {
            let entry = DictationEntry.make(
                id: UUID(), text: "Dictation \(index)", wordCount: 2, duration: 1,
                mode: .dictation, date: date.addingTimeInterval(Double(index))
            )
            entry.deliveryVerification = index == 0 ? "unverified" : "verified"
            entry.deliveryRecoveryDismissed = index != 0
            context.insert(entry)
        }
        XCTAssertTrue(store.saveChanges())

        let feed = FeedManager()
        await feed.load(from: store)
        var descriptor = FetchDescriptor<DictationEntry>(
            predicate: #Predicate { $0.deliveryRecoveryDismissed == false },
            sortBy: [SortDescriptor(\DictationEntry.date, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        let pending = try XCTUnwrap(store.fetch(descriptor).first)
        let recentIDs = feed.items.map(\.id)
        XCTAssertEqual(recentIDs.count, 200)
        XCTAssertFalse(recentIDs.contains(pending.id))

        let detail = try XCTUnwrap(feed.itemForDetail(id: pending.id))
        XCTAssertEqual(detail.text, "Dictation 0")
        XCTAssertEqual(detail.kind, .dictation)
        XCTAssertEqual(feed.items.map(\.id), recentIDs)
        XCTAssertEqual(feed.items.first?.text, "Dictation 200")

        let deleted = await store.delete(pending)
        XCTAssertTrue(deleted)
        XCTAssertNil(feed.itemForDetail(id: detail.id))
    }

    func testUnknownAccessibilityIsNotMistakenForNonEditableFocus() {
        XCTAssertEqual(DeliveryRecoveryPolicy.focus(role: nil, subrole: nil, isTerminal: false), .unknown)
        XCTAssertEqual(DeliveryRecoveryPolicy.focus(role: "AXGroup", subrole: nil, isTerminal: false), .unknown)
        XCTAssertEqual(DeliveryRecoveryPolicy.focus(role: "AXTextArea", subrole: nil, isTerminal: true), .unknown)
        XCTAssertEqual(DeliveryRecoveryPolicy.focus(role: "AXButton", subrole: nil, isTerminal: false), .unsuitable)
        XCTAssertEqual(DeliveryRecoveryPolicy.focus(role: "AXTextField", subrole: "AXSecureTextField", isTerminal: true), .unsuitable)
    }

    func testDeliveredEntryBecomesReminderOnlyWhenItNeedsRecovery() {
        let older = UUID()
        let delivered = UUID()
        XCTAssertEqual(
            DeliveryRecoveryPolicy.pendingReminderUpdate(current: older, deliveredEntryID: delivered, deliveredEntryNeedsReminder: true),
            .point(delivered)
        )
        XCTAssertEqual(
            DeliveryRecoveryPolicy.pendingReminderUpdate(current: nil, deliveredEntryID: delivered, deliveredEntryNeedsReminder: true),
            .point(delivered)
        )
        XCTAssertEqual(
            DeliveryRecoveryPolicy.pendingReminderUpdate(current: delivered, deliveredEntryID: delivered, deliveredEntryNeedsReminder: true),
            .unchanged
        )
    }

    func testConfirmedDeliveryLeavesOlderReminderAndOnlyRequeriesWhenItWasTheReminder() {
        let older = UUID()
        let delivered = UUID()
        XCTAssertEqual(
            DeliveryRecoveryPolicy.pendingReminderUpdate(current: older, deliveredEntryID: delivered, deliveredEntryNeedsReminder: false),
            .unchanged
        )
        XCTAssertEqual(
            DeliveryRecoveryPolicy.pendingReminderUpdate(current: nil, deliveredEntryID: delivered, deliveredEntryNeedsReminder: false),
            .unchanged
        )
        XCTAssertEqual(
            DeliveryRecoveryPolicy.pendingReminderUpdate(current: delivered, deliveredEntryID: delivered, deliveredEntryNeedsReminder: false),
            .requery
        )
    }

    func testSwitchingTabsFieldsOrAppsInvalidatesSpeechStopDestination() {
        XCTAssertTrue(DeliveryRecoveryPolicy.destinationChanged(expectedPID: 1, currentPID: 2, sameWindow: nil, sameField: nil))
        XCTAssertTrue(DeliveryRecoveryPolicy.destinationChanged(expectedPID: 1, currentPID: 1, sameWindow: false, sameField: true))
        XCTAssertTrue(DeliveryRecoveryPolicy.destinationChanged(expectedPID: 1, currentPID: 1, sameWindow: true, sameField: false))
        XCTAssertFalse(DeliveryRecoveryPolicy.destinationChanged(expectedPID: 1, currentPID: 1, sameWindow: nil, sameField: nil))
    }

    func testPendingTranscriptAndRecoveryStateSurviveStoreReopen() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Recovery.store")
        let id = UUID()
        do {
            let store = DataStore(storeURLOverride: url)
            await store.setup()
            let entry = DictationEntry.make(id: id, text: "Saved before paste", wordCount: 3, duration: 1, mode: .dictation, date: Date())
            entry.deliveryVerification = "pending"
            entry.deliveryRecoveryDismissed = false
            let saved = await store.save(entry)
            XCTAssertTrue(saved)
        }
        let reopened = DataStore(storeURLOverride: url)
        await reopened.setup()
        let entry = try XCTUnwrap(reopened.dictationEntry(id: id))
        XCTAssertEqual(entry.text, "Saved before paste")
        XCTAssertEqual(entry.deliveryVerification, "pending")
        XCTAssertEqual(entry.deliveryRecoveryDismissed, false)
        entry.deliveryVerification = "unverified"
        entry.deliveryTargetBundleId = "com.google.Chrome"
        XCTAssertTrue(reopened.saveChanges())
    }

    func testOversizedOrHeavyClipboardIsPreservedWhenCopyIsOff() async {
        final class NonMaterializedImageProvider: NSObject, NSPasteboardItemDataProvider {
            var didProvide = false

            func pasteboard(
                _ pasteboard: NSPasteboard?,
                item: NSPasteboardItem,
                provideDataForType type: NSPasteboard.PasteboardType
            ) {
                didProvide = true
                item.setData(Data(repeating: 0xAB, count: 1024), forType: type)
            }
        }

        // Oversized text clipboard + copy off: recovery must never overwrite it.
        await withPasteboard { board in
            let original = "previous clipboard payload exceeding cap"
            board.setString(original, forType: .string)
            let manager = PasteManager(
                pasteboard: board,
                maxPasteboardSnapshotBytes: 8
            ) { _, _ in
                .init(delivered: true, receipt: nil, verification: .unverified)
            }
            let result = await deliver(manager, copy: false)
            XCTAssertFalse(result.copiedToClipboard)
            XCTAssertEqual(board.string(forType: .string), original)
            XCTAssertNil(manager.recoveryClipboardHoldRemaining)
        }

        // Lazy image clipboard + copy off: never materializes or overwrites it.
        await withPasteboard { board in
            let provider = NonMaterializedImageProvider()
            let item = NSPasteboardItem()
            XCTAssertTrue(item.setDataProvider(provider, forTypes: [.png]))
            board.clearContents()
            XCTAssertTrue(board.writeObjects([item]))

            let changeCountBefore = board.changeCount
            let manager = PasteManager(pasteboard: board) { _, _ in
                .init(delivered: true, receipt: nil, verification: .unverified)
            }
            let result = await deliver(manager, copy: false)
            XCTAssertFalse(result.copiedToClipboard)
            XCTAssertFalse(provider.didProvide)
            XCTAssertEqual(board.changeCount, changeCountBefore)
            XCTAssertNil(manager.recoveryClipboardHoldRemaining)
        }

        // Explicit copy requested still writes the dictation text.
        await withPasteboard { board in
            board.setString("previous clipboard payload exceeding cap", forType: .string)
            let manager = PasteManager(
                pasteboard: board,
                maxPasteboardSnapshotBytes: 8
            ) { _, _ in
                .init(delivered: true, receipt: nil, verification: .unverified)
            }
            let result = await deliver(manager, copy: true)
            XCTAssertTrue(result.copiedToClipboard)
            XCTAssertEqual(board.string(forType: .string), "Recovered words")
            XCTAssertNil(manager.recoveryClipboardHoldRemaining)
        }
    }

    func testRefreshPendingDeliveryRecoveryAsyncLoadsNewestUndismissedID() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("delivery-recovery-async-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await store.setup()
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            dataStore: store
        )

        let olderID = UUID()
        let newerID = UUID()
        let dismissedID = UUID()
        let older = DictationEntry(
            id: olderID,
            text: "Older dictation",
            appName: "Notes",
            bundleId: "com.apple.Notes",
            wordCount: 2,
            duration: 1,
            mode: .dictation,
            date: Date(timeIntervalSince1970: 1_750_000_000)
        )
        older.deliveryRecoveryDismissed = false
        let newer = DictationEntry(
            id: newerID,
            text: "Newer dictation",
            appName: "Notes",
            bundleId: "com.apple.Notes",
            wordCount: 2,
            duration: 1,
            mode: .dictation,
            date: Date(timeIntervalSince1970: 1_750_000_100)
        )
        newer.deliveryRecoveryDismissed = false
        let dismissed = DictationEntry(
            id: dismissedID,
            text: "Dismissed dictation",
            appName: "Notes",
            bundleId: "com.apple.Notes",
            wordCount: 2,
            duration: 1,
            mode: .dictation,
            date: Date(timeIntervalSince1970: 1_750_000_200)
        )
        dismissed.deliveryRecoveryDismissed = true
        _ = await store.save(older)
        _ = await store.save(newer)
        _ = await store.save(dismissed)

        await appState.refreshPendingDeliveryRecoveryAsync()
        XCTAssertEqual(appState.pendingDeliveryRecoveryID, newerID)

        // Newer explicit update invalidates an in-flight async refresh.
        final class RefreshGate: @unchecked Sendable {
            private let lock = NSLock()
            private var startedContinuation: CheckedContinuation<Void, Never>?
            private var releaseContinuation: CheckedContinuation<UUID?, Never>?
            private var didStart = false
            private var pendingReturnID: UUID?

            func waitForStart() async {
                await withCheckedContinuation { continuation in
                    let shouldResumeImmediately = lock.withLock { () -> Bool in
                        if didStart { return true }
                        startedContinuation = continuation
                        return false
                    }
                    if shouldResumeImmediately {
                        continuation.resume()
                    }
                }
            }

            func waitForRelease() async -> UUID? {
                await withCheckedContinuation { continuation in
                    let (toResume, earlyReturn) = lock.withLock { () -> (CheckedContinuation<Void, Never>?, UUID??) in
                        didStart = true
                        let start = startedContinuation
                        startedContinuation = nil
                        if let pending = pendingReturnID {
                            pendingReturnID = nil
                            return (start, .some(pending))
                        }
                        releaseContinuation = continuation
                        return (start, nil)
                    }
                    toResume?.resume()
                    if let earlyReturn {
                        continuation.resume(returning: earlyReturn)
                    }
                }
            }

            func release(returning id: UUID?) {
                let continuation = lock.withLock { () -> CheckedContinuation<UUID?, Never>? in
                    if let release = releaseContinuation {
                        releaseContinuation = nil
                        return release
                    }
                    pendingReturnID = id
                    return nil
                }
                continuation?.resume(returning: id)
            }
        }

        let gate = RefreshGate()
        let overrideID = UUID()
        let refreshTask = Task {
            await appState.refreshPendingDeliveryRecoveryAsync {
                await gate.waitForRelease()
            }
        }
        await gate.waitForStart()
        appState.pendingDeliveryRecoveryID = overrideID
        gate.release(returning: newerID)
        await refreshTask.value
        XCTAssertEqual(appState.pendingDeliveryRecoveryID, overrideID)
    }
}
