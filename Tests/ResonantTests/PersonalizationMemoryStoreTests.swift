import Foundation
import os
import SwiftData
import XCTest
@testable import Resonant

@MainActor
final class PersonalizationMemoryStoreTests: XCTestCase {
    func testFeedbackEventTracksEditsIndependentlyOfSafeCorrectionPairs() {
        let event = DictationFeedbackEvent(
            pastedText: "Ship this.",
            editedText: "Ship this!",
            rawTranscript: nil,
            corrections: [],
            context: CorrectionObservationContext(
                appName: nil,
                bundleId: nil,
                windowTitle: nil,
                browserURL: nil,
                contextPacket: nil
            ),
            capabilities: .correctionDerivedMutations
        )

        XCTAssertTrue(event.wasEdited)
        XCTAssertTrue(event.hadCorrection)
    }

    func testFeedbackWithoutCorrectionCapabilityCannotMutateStore() async {
        let store = PersonalizationMemoryStore()
        let surface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "Alex - Slack",
            browserURL: nil
        )
        let context = CorrectionObservationContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL,
            contextPacket: nil
        )

        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "ask jon smythe",
            editedText: "ask John Smythe",
            rawTranscript: "ask jon smythe",
            corrections: [
                StoredCorrectionPair(
                    spoken: "jon smythe",
                    written: "John Smythe",
                    spokenIsRealWord: false
                )
            ],
            context: context,
            capabilities: .none
        ))

        XCTAssertEqual(store.snapshot(for: surface), .empty)
        XCTAssertTrue(store.recognitionBiasTerms().isEmpty)
        let controls = await store.controlsSnapshot()
        XCTAssertTrue(controls.entities.isEmpty)
    }

    func testFeedbackCompatibilityInitializerFailsClosed() {
        let event = DictationFeedbackEvent(
            pastedText: "before",
            editedText: "after",
            rawTranscript: nil,
            corrections: [],
            context: CorrectionObservationContext(
                appName: nil,
                bundleId: nil,
                windowTitle: nil,
                browserURL: nil,
                contextPacket: nil
            )
        )

        XCTAssertEqual(event.capabilities, .none)
    }

    func testDirectMutationEntryPointsFailClosedWithoutMatchingCapabilities() async {
        let store = PersonalizationMemoryStore()
        let surface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )
        let context = CorrectionObservationContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL,
            contextPacket: nil
        )

        await store.recordCorrection(
            spoken: "jon smythe",
            written: "John Smythe",
            spokenIsRealWord: false,
            context: context
        )
        await store.recordFormattingEditSignals(
            pastedText: "Sounds good.",
            editedText: "Sounds good",
            context: context
        )
        store.recordFormatCorrections(
            pasted: "the resonant team",
            edited: "the Resonant team",
            context: context
        )
        await store.recordStyleTransition(StyleTransitionFeedbackRequest(
            pastedText: "Sounds good",
            editedText: "sounds good",
            context: context,
            capabilities: .none
        ))
        await store.recordAutoSentDelivery(RawTranscriptHabitFeedbackRequest(
            rawTranscript: "sounds good",
            context: context,
            capabilities: .correctionDerivedMutations
        ))

        XCTAssertEqual(store.snapshot(for: surface), .empty)
        XCTAssertEqual(store.stylePolicy(for: surface), .inherit)
        XCTAssertNil(store.preferredWordCasing(for: "resonant"))
        let controls = await store.controlsSnapshot()
        XCTAssertTrue(controls.formatPreferences.isEmpty)
    }

    func testLearningEngineInterfaceRecordsFeedbackAndDashboardSnapshot() async {
        let store = PersonalizationMemoryStore()
        let learningEngine: PersonalizationLearningEngine = store
        let dashboardDataSource: PersonalizationDashboardDataSource = store
        let surface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "Alex - Slack",
            browserURL: nil
        )
        let context = CorrectionObservationContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL,
            contextPacket: nil
        )

        await learningEngine.recordFeedback(DictationFeedbackEvent(
            pastedText: "ask jon smythe",
            editedText: "ask John Smythe",
            rawTranscript: "ask jon smythe",
            corrections: [
                StoredCorrectionPair(
                    spoken: "jon smythe",
                    written: "John Smythe",
                    spokenIsRealWord: false
                )
            ],
            context: context,
            capabilities: .correctionDerivedMutations
        ))

        let snapshot = learningEngine.snapshot(for: surface)
        let dashboard = await dashboardDataSource.dashboardSnapshot()

        XCTAssertTrue(snapshot.biasTerms.contains("John Smythe"))
        XCTAssertEqual(dashboard.entityConsumers.eligible, 1)
        XCTAssertTrue(dashboard.topEntities.contains { $0.value == "John Smythe" })
    }

    func testControlInterfacePinsAndSuppressesLearnedEntity() async throws {
        let store = PersonalizationMemoryStore()
        let learningEngine: PersonalizationLearningEngine = store
        let controlDataSource: PersonalizationControlDataSource = store
        let surface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "Alex - Slack",
            browserURL: nil
        )
        let context = CorrectionObservationContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL,
            contextPacket: nil
        )

        await learningEngine.recordFeedback(DictationFeedbackEvent(
            pastedText: "ask jon smythe",
            editedText: "ask John Smythe",
            rawTranscript: nil,
            corrections: [
                StoredCorrectionPair(
                    spoken: "jon smythe",
                    written: "John Smythe",
                    spokenIsRealWord: false
                )
            ],
            context: context,
            capabilities: .correctionDerivedMutations
        ))

        let initial = await controlDataSource.controlsSnapshot()
        let entityID = try XCTUnwrap(initial.entities.first?.id)

        await controlDataSource.setEntityPinned(id: entityID, isPinned: true)
        let pinned = await controlDataSource.controlsSnapshot()
        XCTAssertTrue(pinned.entities.first { $0.id == entityID }?.isUserPinned == true)
        XCTAssertFalse(pinned.entities.first { $0.id == entityID }?.isSuppressed == true)

        await controlDataSource.setEntitySuppressed(id: entityID, isSuppressed: true)
        let suppressed = await controlDataSource.controlsSnapshot()
        XCTAssertTrue(suppressed.entities.first { $0.id == entityID }?.isSuppressed == true)
        XCTAssertFalse(suppressed.entities.first { $0.id == entityID }?.isUserPinned == true)
    }

    func testEvaluationEngineScoresRecentCorrectionEvents() {
        let events = [
            PersonalizationEvaluationInput(
                id: UUID(),
                timestamp: Date(),
                appName: "Slack",
                surfaceKind: "chat",
                pastedText: "ask jon smythe",
                editedText: "ask John Smythe",
                corrections: [
                    StoredCorrectionPair(
                        spoken: "jon smythe",
                        written: "John Smythe",
                        spokenIsRealWord: false
                    )
                ],
                hadCorrection: true
            ),
            PersonalizationEvaluationInput(
                id: UUID(),
                timestamp: Date(),
                appName: "Slack",
                surfaceKind: "chat",
                pastedText: "sounds good",
                editedText: "sounds good",
                corrections: [],
                hadCorrection: false
            ),
        ]

        let snapshot = PersonalizationEvaluationEngine.evaluate(
            events,
            outcomes: .unavailable
        )

        XCTAssertEqual(snapshot.correctionLogEventCount, 2)
        XCTAssertEqual(snapshot.editedCorrectionLogEventCount, 1)
        XCTAssertEqual(snapshot.outcomes, .unavailable)
        XCTAssertEqual(snapshot.topCorrections.first?.written, "John Smythe")
        XCTAssertGreaterThan(snapshot.averageNormalizedEditDistance, 0)
    }

    func testCorrectionCreatesScopedBiasEntity() async {
        let store = PersonalizationMemoryStore()
        let surface = SurfaceClassifier.classify(
            appName: "Chrome",
            bundleId: "com.google.chrome",
            windowTitle: "Follow up with Sarah Chen - Gmail",
            browserURL: "https://mail.google.com/mail/u/0/#inbox"
        )
        let context = CorrectionObservationContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL,
            contextPacket: nil
        )

        await store.recordCorrection(
            spoken: "sarah shin",
            written: "Sarah Chen",
            spokenIsRealWord: false,
            context: context,
            capabilities: .correctionDerivedMutations
        )

        let snapshot = store.snapshot(for: surface)

        XCTAssertTrue(snapshot.biasTerms.contains("Sarah Chen"))
        XCTAssertTrue(snapshot.entities.contains {
            $0.type == .personName
                && $0.value == "Sarah Chen"
                && $0.source == .correctionMemory
        })
    }

    func testReversedCorrectionSuppressesLearnedEntity() async {
        let store = PersonalizationMemoryStore()
        let surface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "Alex - Slack",
            browserURL: nil
        )
        let context = CorrectionObservationContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL,
            contextPacket: nil
        )

        await store.recordCorrection(
            spoken: "sarah shin",
            written: "Sarah Chen",
            spokenIsRealWord: false,
            context: context,
            capabilities: .correctionDerivedMutations
        )
        await store.recordCorrection(
            spoken: "Sarah Chen",
            written: "sarah shin",
            spokenIsRealWord: false,
            context: context,
            capabilities: .correctionDerivedMutations
        )

        let snapshot = store.snapshot(for: surface)

        XCTAssertFalse(snapshot.biasTerms.contains("Sarah Chen"))
    }

    func testChangedLearnedEntityDemotesPreviousOutput() async {
        let store = PersonalizationMemoryStore()
        let surface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "Alex - Slack",
            browserURL: nil
        )
        let context = CorrectionObservationContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL,
            contextPacket: nil
        )

        await store.recordCorrection(
            spoken: "sarah shin",
            written: "Sarah Chen",
            spokenIsRealWord: false,
            context: context,
            capabilities: .correctionDerivedMutations
        )
        await store.recordCorrection(
            spoken: "Sarah Chen",
            written: "Sarah Cheung",
            spokenIsRealWord: false,
            context: context,
            capabilities: .correctionDerivedMutations
        )

        let snapshot = store.snapshot(for: surface)

        XCTAssertFalse(snapshot.biasTerms.contains("Sarah Chen"))
        XCTAssertTrue(snapshot.biasTerms.contains("Sarah Cheung"))
    }

    func testCorrectionPreservesSocialHandleAndChannelPrefixes() async {
        let store = PersonalizationMemoryStore()
        let surface = SurfaceClassifier.classify(
            appName: "Safari",
            bundleId: "com.apple.Safari",
            windowTitle: "Post from @alex_dev / X",
            browserURL: "https://x.com/alex_dev/status/123"
        )
        let context = CorrectionObservationContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL,
            contextPacket: nil
        )

        await store.recordCorrection(
            spoken: "at alex dev",
            written: "@alex_dev",
            spokenIsRealWord: false,
            context: context,
            capabilities: .correctionDerivedMutations
        )
        await store.recordCorrection(
            spoken: "general",
            written: "#general",
            spokenIsRealWord: false,
            context: context,
            capabilities: .correctionDerivedMutations
        )

        let snapshot = store.snapshot(for: surface)

        XCTAssertTrue(snapshot.entities.contains { $0.type == .personHandle && $0.value == "@alex_dev" })
        XCTAssertTrue(snapshot.entities.contains { $0.type == .chatChannel && $0.value == "#general" })
    }

    func testWebMemoryScopesBySiteInsteadOfBrowserApp() async {
        let store = PersonalizationMemoryStore()
        let chromeGmail = SurfaceClassifier.classify(
            appName: "Chrome",
            bundleId: "com.google.chrome",
            windowTitle: "Follow up with Sarah Chen - Gmail",
            browserURL: "https://mail.google.com/mail/u/0/#inbox"
        )
        let context = CorrectionObservationContext(
            appName: chromeGmail.appName,
            bundleId: chromeGmail.bundleId,
            windowTitle: chromeGmail.windowTitle,
            browserURL: chromeGmail.browserURL,
            contextPacket: nil
        )

        await store.recordCorrection(
            spoken: "sarah shin",
            written: "Sarah Chen",
            spokenIsRealWord: false,
            context: context,
            capabilities: .correctionDerivedMutations
        )

        let safariGmail = SurfaceClassifier.classify(
            appName: "Safari",
            bundleId: "com.apple.Safari",
            windowTitle: "Follow up with Sarah Chen - Gmail",
            browserURL: "https://mail.google.com/mail/u/0/#inbox"
        )
        let unrelatedSite = SurfaceClassifier.classify(
            appName: "Safari",
            bundleId: "com.apple.Safari",
            windowTitle: "X",
            browserURL: "https://x.com/home"
        )

        XCTAssertTrue(store.snapshot(for: safariGmail).biasTerms.contains("Sarah Chen"))
        XCTAssertFalse(store.snapshot(for: unrelatedSite).biasTerms.contains("Sarah Chen"))
    }

    func testDesktopMemoryRequiresMatchingAppScope() async {
        let store = PersonalizationMemoryStore()
        let slack = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "Alex - Slack",
            browserURL: nil
        )
        let context = CorrectionObservationContext(
            appName: slack.appName,
            bundleId: slack.bundleId,
            windowTitle: slack.windowTitle,
            browserURL: slack.browserURL,
            contextPacket: nil
        )

        await store.recordCorrection(
            spoken: "sarah shin",
            written: "Sarah Chen",
            spokenIsRealWord: false,
            context: context,
            capabilities: .correctionDerivedMutations
        )

        let unknownSurface = SurfaceClassifier.classify(
            appName: "Unknown",
            bundleId: nil,
            windowTitle: "Untitled",
            browserURL: nil
        )

        XCTAssertFalse(store.snapshot(for: unknownSurface).biasTerms.contains("Sarah Chen"))
    }

    func testChatStyleUsesDirectTransitionsAndRawTranscriptHabits() async {
        let store = PersonalizationMemoryStore()
        let surface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )
        let context = CorrectionObservationContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL,
            contextPacket: nil
        )

        for text in ["Sounds good", "Works for me", "Let's do it tomorrow"] {
            await store.recordStyleTransition(StyleTransitionFeedbackRequest(
                pastedText: text,
                editedText: text.prefix(1).lowercased() + String(text.dropFirst()),
                context: context,
                capabilities: .correctionDerivedMutations
            ))
        }
        for text in ["sounds good", "works for me", "let's do it tomorrow"] {
            await store.recordAutoSentDelivery(RawTranscriptHabitFeedbackRequest(
                rawTranscript: text,
                context: context,
                capabilities: .rawTranscriptHabits
            ))
        }

        let snapshot = store.snapshot(for: surface)

        XCTAssertTrue(snapshot.styleHint?.contains("lowercase") == true)
        XCTAssertTrue(snapshot.styleHint?.contains("concise") == true)
    }

    func testVersionedProfileHoldoutKeepsAvailableMemoryButSelectsNoCandidates() async {
        let store = PersonalizationMemoryStore(profileAssignmentSeed: "unit-test-profile")
        let surface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )
        let context = CorrectionObservationContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL,
            contextPacket: nil
        )

        await store.recordCorrection(
            spoken: "sarah shin",
            written: "Sarah Chen",
            spokenIsRealWord: false,
            context: context,
            capabilities: .correctionDerivedMutations
        )
        for text in ["Sounds good", "Works for me", "Let's do it tomorrow"] {
            await store.recordStyleTransition(StyleTransitionFeedbackRequest(
                pastedText: text,
                editedText: text.prefix(1).lowercased() + String(text.dropFirst()),
                context: context,
                capabilities: .correctionDerivedMutations
            ))
        }

        let profile = PersonalizationProfileBuilder.build(
            surface: surface,
            snapshot: store.snapshot(for: surface),
            styleSampleCount: 3,
            seed: "unit-test-profile",
            holdoutRate: 100
        )

        XCTAssertEqual(profile.metadata.variant, .holdout)
        XCTAssertFalse(profile.metadata.isSelectedForPacket)
        XCTAssertGreaterThan(profile.metadata.availableEntityCount, 0)
        XCTAssertEqual(profile.metadata.selectedEntityCount, 0)
        XCTAssertTrue(profile.metadata.styleHintAvailable)
        XCTAssertFalse(profile.metadata.styleHintSelected)
        XCTAssertTrue(profile.availableSnapshot.biasTerms.contains("Sarah Chen"))
    }

    func testVersionedProfilePersonalizedVariantSelectsCandidates() async {
        let store = PersonalizationMemoryStore(profileAssignmentSeed: "unit-test-profile")
        let surface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )
        let context = CorrectionObservationContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL,
            contextPacket: nil
        )

        await store.recordCorrection(
            spoken: "sarah shin",
            written: "Sarah Chen",
            spokenIsRealWord: false,
            context: context,
            capabilities: .correctionDerivedMutations
        )

        let profile = PersonalizationProfileBuilder.build(
            surface: surface,
            snapshot: store.snapshot(for: surface),
            styleSampleCount: 0,
            seed: "unit-test-profile",
            holdoutRate: 0
        )

        XCTAssertEqual(profile.metadata.variant, .personalized)
        XCTAssertTrue(profile.metadata.isSelectedForPacket)
        XCTAssertEqual(profile.metadata.availableEntityCount, profile.metadata.selectedEntityCount)
    }

    func testContextPacketAttachesProfileMetadataAndHonorsHoldout() async {
        let store = PersonalizationMemoryStore(profileAssignmentSeed: "unit-test-profile")
        let surface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )
        let context = CorrectionObservationContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL,
            contextPacket: nil
        )

        await store.recordCorrection(
            spoken: "sarah shin",
            written: "Sarah Chen",
            spokenIsRealWord: false,
            context: context,
            capabilities: .correctionDerivedMutations
        )

        let profile = PersonalizationProfileBuilder.build(
            surface: surface,
            snapshot: store.snapshot(for: surface),
            styleSampleCount: 0,
            seed: "unit-test-profile",
            holdoutRate: 100
        )
        let packet = ContextPacketBuilder.build(
            transcript: "ask sarah",
            hot: ContextExtractor.HotContext(
                appName: "Slack",
                bundleId: "com.tinyspeck.slackmacgap",
                windowTitle: "general - Slack"
            ),
            personalizationProfile: profile
        )

        XCTAssertEqual(packet.personalizationProfile?.variant, .holdout)
        XCTAssertFalse(packet.entities.contains {
            $0.source == .correctionMemory && $0.value == "Sarah Chen"
        })
    }

    func testRepeatedListStrippingLearnsSuppressAutoLists() async {
        let store = PersonalizationMemoryStore()
        let surface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "Alex - Slack",
            browserURL: nil
        )
        let context = CorrectionObservationContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL,
            contextPacket: nil
        )

        XCTAssertEqual(store.formattingPreferences(for: surface), .neutral)

        for _ in 0..<3 {
            await store.recordFormattingEditSignals(
                pastedText: "- Milk\n- Eggs\n- Bread",
                editedText: "Milk, eggs, bread",
                context: context,
                capabilities: .correctionDerivedMutations
            )
        }

        let preferences = store.formattingPreferences(for: surface)
        XCTAssertTrue(preferences.suppressAutoLists)
        XCTAssertFalse(preferences.omitTrailingPeriod)

        // A different surface is unaffected.
        let mailSurface = SurfaceClassifier.classify(
            appName: "Mail",
            bundleId: "com.apple.mail",
            windowTitle: "New Message",
            browserURL: nil
        )
        XCTAssertEqual(store.formattingPreferences(for: mailSurface), .neutral)
    }

    func testKeepingListsOutweighsOccasionalStrip() async {
        let store = PersonalizationMemoryStore()
        let surface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "Alex - Slack",
            browserURL: nil
        )
        let context = CorrectionObservationContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL,
            contextPacket: nil
        )

        for _ in 0..<3 {
            await store.recordFormattingEditSignals(
                pastedText: "- Milk\n- Eggs",
                editedText: "Milk, eggs",
                context: context,
                capabilities: .correctionDerivedMutations
            )
        }
        for _ in 0..<2 {
            await store.recordFormattingEditSignals(
                pastedText: "Milk\nEggs",
                editedText: "- Milk\n- Eggs",
                context: context,
                capabilities: .correctionDerivedMutations
            )
        }

        // 3 strips vs 2 keeps fails the 2x dominance requirement.
        XCTAssertFalse(store.formattingPreferences(for: surface).suppressAutoLists)
    }

    func testRepeatedTrailingPeriodStrippingLearnsOmission() async {
        let store = PersonalizationMemoryStore()
        let surface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "Alex - Slack",
            browserURL: nil
        )
        let context = CorrectionObservationContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL,
            contextPacket: nil
        )

        for index in 0..<3 {
            await store.recordFormattingEditSignals(
                pastedText: "Sounds good number \(index).",
                editedText: "Sounds good number \(index)",
                context: context,
                capabilities: .correctionDerivedMutations
            )
        }

        XCTAssertTrue(store.formattingPreferences(for: surface).omitTrailingPeriod)
    }

    func testConfigurationApplyingPreferencesPreservesGlobalGates() {
        let configuration = PostProcessingConfiguration(
            removeFillersEnabled: true,
            removeFalseStartsEnabled: true,
            itnEnabled: true,
            autoPunctuationEnabled: true,
            bulletPointsEnabled: true
        )

        var preferences = DictationFormattingPreferences()
        preferences.suppressAutoLists = true
        preferences.omitTrailingPeriod = true

        let adjusted = configuration.applying(preferences)
        XCTAssertTrue(
            adjusted.bulletPointsEnabled,
            "global list permission remains a distinct hard-veto signal"
        )
        XCTAssertEqual(adjusted.learnedStylePolicy.listMarkers, .omit)
        XCTAssertEqual(adjusted.learnedStylePolicy.trailingPeriod, .omit)
        XCTAssertFalse(adjusted.suppressTrailingPunctuation)
        XCTAssertTrue(adjusted.autoPunctuationEnabled, "learned policy cannot change the global gate")
        XCTAssertTrue(adjusted.itnEnabled)

        let untouched = configuration.applying(DictationFormattingPreferences.neutral)
        XCTAssertEqual(untouched, configuration)
    }

    func testSnapshotMatchesSharedEligibilityAndRankingHelpers() async throws {
        let store = PersonalizationMemoryStore()
        let slackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "Alex - Slack",
            browserURL: nil
        )
        let slackContext = CorrectionObservationContext(
            appName: slackSurface.appName,
            bundleId: slackSurface.bundleId,
            windowTitle: slackSurface.windowTitle,
            browserURL: slackSurface.browserURL,
            contextPacket: nil
        )
        let mailSurface = SurfaceClassifier.classify(
            appName: "Mail",
            bundleId: "com.apple.mail",
            windowTitle: "Re: Plan",
            browserURL: nil
        )
        let mailContext = CorrectionObservationContext(
            appName: mailSurface.appName,
            bundleId: mailSurface.bundleId,
            windowTitle: mailSurface.windowTitle,
            browserURL: mailSurface.browserURL,
            contextPacket: nil
        )

        let slackEdits: [(spoken: String, written: String)] = [
            ("jon smythe", "John Smythe"),
            ("dana scully", "Dana Scully"),
            ("fox mulder", "Fox Mulder")
        ]
        for pair in slackEdits {
            await store.recordFeedback(DictationFeedbackEvent(
                pastedText: "Ask \(pair.spoken)",
                editedText: "Ask \(pair.written)",
                rawTranscript: "ask \(pair.spoken)",
                corrections: [
                    StoredCorrectionPair(
                        spoken: pair.spoken,
                        written: pair.written,
                        spokenIsRealWord: false
                    )
                ],
                context: slackContext,
                capabilities: .correctionDerivedMutations
            ))
        }

        for index in 0..<3 {
            await store.recordFormattingEditSignals(
                pastedText: "Sounds good \(index)",
                editedText: "sounds good \(index)",
                context: slackContext,
                capabilities: .correctionDerivedMutations
            )
        }

        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "Email walter white",
            editedText: "Email Walter White",
            rawTranscript: "email walter white",
            corrections: [
                StoredCorrectionPair(
                    spoken: "walter white",
                    written: "Walter White",
                    spokenIsRealWord: false
                )
            ],
            context: mailContext,
            capabilities: .correctionDerivedMutations
        ))

        let controls = await store.controlsSnapshot()
        let danaID = try XCTUnwrap(controls.entities.first { $0.value == "Dana Scully" }?.id)
        let foxID = try XCTUnwrap(controls.entities.first { $0.value == "Fox Mulder" }?.id)
        await store.setEntityPinned(id: danaID, isPinned: true)
        await store.setEntitySuppressed(id: foxID, isSuppressed: true)

        let snapshot = store.snapshot(for: slackSurface)
        let values = snapshot.entities.map(\.value)
        XCTAssertEqual(values.first, "Dana Scully")
        XCTAssertTrue(values.contains("John Smythe"))
        XCTAssertFalse(values.contains("Fox Mulder"))
        XCTAssertFalse(values.contains("Walter White"))

        let styleHint = try XCTUnwrap(snapshot.styleHint)
        XCTAssertTrue(styleHint.contains("lowercase opening"))
        let slackStyle = try XCTUnwrap(
            controls.styles.first { $0.scope == "chat / app:com.tinyspeck.slackmacgap" }
        )
        XCTAssertEqual(styleHint, slackStyle.summary)
    }

    func testEntityScorePreservesOptionalEqualityForNilScopes() {
        let now = Date()
        let neutralSurface = SurfaceClassifier.classify(
            appName: nil,
            bundleId: nil,
            windowTitle: nil,
            browserURL: nil
        )
        let slackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "Alex - Slack",
            browserURL: nil
        )
        let record = PersonalizationMemoryStore.record(
            from: LearnedContextEntity(
                type: ContextEntityType.customTerm.rawValue,
                value: "Resonant",
                normalizedValue: "resonant",
                appScope: nil,
                siteScope: nil,
                surfaceKind: SurfaceKind.other.rawValue,
                projectScope: nil,
                confidence: 0.70,
                positiveCount: 2,
                negativeCount: 0,
                source: EvidenceSource.correctionMemory.rawValue,
                isUserPinned: false,
                isSuppressed: false,
                createdAt: now,
                lastSeenAt: now
            )
        )

        XCTAssertEqual(
            PersonalizationMemoryStore.entityScore(record, for: neutralSurface, now: now),
            1.34,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            PersonalizationMemoryStore.entityScore(record, for: slackSurface, now: now),
            1.08,
            accuracy: 0.0001
        )
    }

    func testControlsSnapshotKeepsSuppressedEntitiesVisiblePastEightyActiveRows() async throws {
        let store = PersonalizationMemoryStore()
        let context = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "Alex - Slack",
            browserURL: nil,
            contextPacket: nil
        )

        await store.recordCorrection(
            spoken: "targetspoken",
            written: "TargetSuppressedTerm",
            spokenIsRealWord: false,
            context: context,
            capabilities: .correctionDerivedMutations
        )
        let initial = await store.controlsSnapshot()
        let targetID = try XCTUnwrap(
            initial.entities.first { $0.value == "TargetSuppressedTerm" }?.id
        )

        for index in 0..<81 {
            await store.recordCorrection(
                spoken: "activespoken\(index)",
                written: "ActiveEntity\(index)",
                spokenIsRealWord: false,
                context: context,
                capabilities: .correctionDerivedMutations
            )
        }

        await store.setEntitySuppressed(id: targetID, isSuppressed: true)
        let snapshot = await store.controlsSnapshot()

        XCTAssertEqual(snapshot.entities.filter { !$0.isSuppressed }.count, 80)
        XCTAssertEqual(snapshot.entities.filter(\.isSuppressed).count, 1)
        XCTAssertEqual(snapshot.entities.count, 81)
        XCTAssertTrue(snapshot.entities.contains { $0.id == targetID && $0.isSuppressed })
        XCTAssertEqual(snapshot.entityConsumers.suppressed, 1)
    }

    func testResetPersonalizationWaitsForReplacedInFlightDebouncedSaveAndDoesNotResurrectRecords() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-PersonalizationReset-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        let storeURL = tempDir.appendingPathComponent("Resonant.store")
        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        let memoryStore = PersonalizationMemoryStore()
        await memoryStore.setupAsync(store: dataStore)

        let context = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "Alex - Slack",
            browserURL: nil,
            contextPacket: nil
        )

        let firstSaveGate = PersonalizationSaveHookGate()
        dataStore.preSaveHookForTesting = { operation in
            if operation == "background_write_save" {
                try firstSaveGate.enterAndWait()
            }
        }
        defer {
            firstSaveGate.resume(error: nil)
            dataStore.preSaveHookForTesting = nil
        }

        await memoryStore.recordCorrection(
            spoken: "first term",
            written: "FirstTerm",
            spokenIsRealWord: false,
            context: context,
            capabilities: .correctionDerivedMutations
        )
        await firstSaveGate.waitUntilEntered()
        dataStore.preSaveHookForTesting = nil

        // Replace the debounced save task while the first detached SwiftData write is blocked.
        await memoryStore.recordCorrection(
            spoken: "second term",
            written: "SecondTerm",
            spokenIsRealWord: false,
            context: context,
            capabilities: .correctionDerivedMutations
        )

        let resetCompleted = OSAllocatedUnfairLock(initialState: false)
        let resetTask = Task { @MainActor in
            let ok = await memoryStore.clearPersonalizationMemoryConfirmingPersistence()
            resetCompleted.withLock { $0 = true }
            return ok
        }

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(resetCompleted.withLock { $0 })

        firstSaveGate.resume(error: nil)
        let resetOK = await resetTask.value
        XCTAssertTrue(resetOK)
        let afterReset = await memoryStore.controlsSnapshot()
        XCTAssertTrue(afterReset.entities.isEmpty)

        let reloaded = PersonalizationMemoryStore()
        await reloaded.setupAsync(store: dataStore)
        let reloadedSnapshot = await reloaded.controlsSnapshot()
        XCTAssertTrue(reloadedSnapshot.entities.isEmpty)
        let persistedEntityIDs = await dataStore.fetchMappedInBackground(
            FetchDescriptor<LearnedContextEntity>()
        ) { $0.id }
        XCTAssertEqual(persistedEntityIDs.count, 0)
    }

    func testImmediateSaveAndSuppressionSerializeWithoutDuplicatingOrReversingSuppression() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-PersonalizationSuppressRace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        let storeURL = tempDir.appendingPathComponent("Resonant.store")
        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        let memoryStore = PersonalizationMemoryStore()
        await memoryStore.setupAsync(store: dataStore)

        let context = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "Alex - Slack",
            browserURL: nil,
            contextPacket: nil
        )

        await memoryStore.recordCorrection(
            spoken: "acme corp",
            written: "AcmeCorp",
            spokenIsRealWord: false,
            context: context,
            capabilities: .correctionDerivedMutations
        )
        let initialSnapshot = await memoryStore.controlsSnapshot()
        let entityID = try XCTUnwrap(
            initialSnapshot.entities.first { $0.value == "AcmeCorp" }?.id
        )

        let firstSaveGate = PersonalizationSaveHookGate()
        dataStore.preSaveHookForTesting = { operation in
            if operation == "background_write_save" {
                try firstSaveGate.enterAndWait()
            }
        }
        defer {
            firstSaveGate.resume(error: nil)
            dataStore.preSaveHookForTesting = nil
        }

        let firstSaveTask = Task { @MainActor in
            await memoryStore.saveChanges()
        }
        await firstSaveGate.waitUntilEntered()
        dataStore.preSaveHookForTesting = nil

        let suppressCompleted = OSAllocatedUnfairLock(initialState: false)
        let suppressTask = Task { @MainActor in
            await memoryStore.setEntitySuppressed(id: entityID, isSuppressed: true)
            suppressCompleted.withLock { $0 = true }
        }

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(suppressCompleted.withLock { $0 })

        firstSaveGate.resume(error: nil)
        await firstSaveTask.value
        await suppressTask.value

        let rows = await dataStore.fetchMappedInBackground(
            FetchDescriptor<LearnedContextEntity>()
        ) { ($0.id, $0.isSuppressed) }
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.0, entityID)
        XCTAssertEqual(rows.first?.1, true)

        let reloaded = PersonalizationMemoryStore()
        await reloaded.setupAsync(store: dataStore)
        let reloadedSnapshot = await reloaded.controlsSnapshot()
        XCTAssertEqual(reloadedSnapshot.entities.count, 1)
        XCTAssertEqual(reloadedSnapshot.entities.first?.id, entityID)
        XCTAssertEqual(reloadedSnapshot.entities.first?.isSuppressed, true)
    }

    func testFormatPreferenceUndoPreservesConcurrentReinforcementAcrossSucceedingAndFailingWrites() async throws {
        struct InjectedPersonalizationSaveError: Error {}

        func makeSeededFormatStore(name: String) async throws -> (URL, Resonant.DataStore, PersonalizationMemoryStore, CorrectionObservationContext, UUID) {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("Resonant-\(name)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let storeURL = tempDir.appendingPathComponent("Resonant.store")
            let dataStore = DataStore(storeURLOverride: storeURL)
            await dataStore.setup()
            XCTAssertTrue(dataStore.isReady)

            let memoryStore = PersonalizationMemoryStore()
            await memoryStore.setupAsync(store: dataStore)
            let surface = SurfaceClassifier.classify(
                appName: "Chrome",
                bundleId: "com.google.chrome",
                windowTitle: "Notes",
                browserURL: "https://example.com/page"
            )
            let context = CorrectionObservationContext(
                appName: surface.appName,
                bundleId: surface.bundleId,
                windowTitle: surface.windowTitle,
                browserURL: surface.browserURL,
                contextPacket: nil
            )
            memoryStore.recordFormatCorrections(
                pasted: "the resonant team met",
                edited: "the Resonant team met",
                context: context,
                capabilities: .correctionDerivedMutations
            )
            memoryStore.recordFormatCorrections(
                pasted: "our resonant work shipped",
                edited: "our Resonant work shipped",
                context: context,
                capabilities: .correctionDerivedMutations
            )
            await memoryStore.saveChanges()
            let pref = try XCTUnwrap(
                memoryStore.formatPreferencesByKey.values.first { $0.preferredValue == "Resonant" }
            )
            XCTAssertEqual(pref.positiveCount, 2)
            XCTAssertFalse(pref.isSuppressed)
            return (tempDir, dataStore, memoryStore, context, pref.id)
        }

        // Case 1: Blocked Undo write succeeds while concurrent reinforcement mutates positiveCount.
        let (dir1, store1, mem1, ctx1, id1) = try await makeSeededFormatStore(name: "FormatUndoRace-Success")
        defer {
            do {
                try FileManager.default.removeItem(at: dir1)
            } catch {}
        }
        let gate1 = PersonalizationSaveHookGate()
        store1.preSaveHookForTesting = { operation in
            if operation == "background_write_save" {
                try gate1.enterAndWait()
            }
        }
        defer {
            gate1.resume(error: nil)
            store1.preSaveHookForTesting = nil
        }

        let undoTask1 = Task { @MainActor in
            await mem1.suppressFormatPreferenceConfirmingPersistence(id: id1)
        }
        await gate1.waitUntilEntered()
        store1.preSaveHookForTesting = nil

        mem1.recordFormatCorrections(
            pasted: "another resonant release landed",
            edited: "another Resonant release landed",
            context: ctx1,
            capabilities: .correctionDerivedMutations
        )
        gate1.resume(error: nil)

        let undoOK1 = await undoTask1.value
        XCTAssertTrue(undoOK1)
        let mid1 = try XCTUnwrap(mem1.formatPreferencesByKey.values.first { $0.id == id1 })
        XCTAssertEqual(mid1.positiveCount, 3)
        XCTAssertTrue(mid1.isSuppressed)
        XCTAssertTrue(mem1.dirtyFormatPreferenceIDs.contains(id1))

        await mem1.saveChanges()
        let reloaded1 = PersonalizationMemoryStore()
        await reloaded1.setupAsync(store: store1)
        let persisted1 = try XCTUnwrap(
            reloaded1.formatPreferencesByKey.values.first { $0.id == id1 }
        )
        XCTAssertEqual(persisted1.positiveCount, 3)
        XCTAssertTrue(persisted1.isSuppressed)

        // Case 2: Blocked Undo write fails while concurrent reinforcement mutates positiveCount.
        let (dir2, store2, mem2, ctx2, id2) = try await makeSeededFormatStore(name: "FormatUndoRace-Fail")
        defer {
            do {
                try FileManager.default.removeItem(at: dir2)
            } catch {}
        }
        let gate2 = PersonalizationSaveHookGate()
        store2.preSaveHookForTesting = { operation in
            if operation == "background_write_save" {
                try gate2.enterAndWait()
            }
        }
        defer {
            gate2.resume(error: nil)
            store2.preSaveHookForTesting = nil
        }

        let undoTask2 = Task { @MainActor in
            await mem2.suppressFormatPreferenceConfirmingPersistence(id: id2)
        }
        await gate2.waitUntilEntered()
        store2.preSaveHookForTesting = nil

        mem2.recordFormatCorrections(
            pasted: "another resonant release landed",
            edited: "another Resonant release landed",
            context: ctx2,
            capabilities: .correctionDerivedMutations
        )
        gate2.resume(error: InjectedPersonalizationSaveError())

        let undoOK2 = await undoTask2.value
        XCTAssertFalse(undoOK2)
        let afterFailConcurrent = try XCTUnwrap(
            mem2.formatPreferencesByKey.values.first { $0.id == id2 }
        )
        XCTAssertEqual(afterFailConcurrent.positiveCount, 3)
        XCTAssertTrue(mem2.dirtyFormatPreferenceIDs.contains(id2))

        // Case 3: Blocked Undo write fails with no concurrent mutation -> rolls back cleanly.
        let (dir3, store3, mem3, _, id3) = try await makeSeededFormatStore(name: "FormatUndoRollback-Fail")
        defer {
            do {
                try FileManager.default.removeItem(at: dir3)
            } catch {}
        }
        let gate3 = PersonalizationSaveHookGate()
        store3.preSaveHookForTesting = { operation in
            if operation == "background_write_save" {
                try gate3.enterAndWait()
            }
        }
        defer {
            gate3.resume(error: nil)
            store3.preSaveHookForTesting = nil
        }

        let undoTask3 = Task { @MainActor in
            await mem3.suppressFormatPreferenceConfirmingPersistence(id: id3)
        }
        await gate3.waitUntilEntered()
        gate3.resume(error: InjectedPersonalizationSaveError())

        let undoOK3 = await undoTask3.value
        XCTAssertFalse(undoOK3)
        let rolledBack = try XCTUnwrap(mem3.formatPreferencesByKey.values.first { $0.id == id3 })
        XCTAssertEqual(rolledBack.positiveCount, 2)
        XCTAssertFalse(rolledBack.isSuppressed)
        XCTAssertFalse(mem3.dirtyFormatPreferenceIDs.contains(id3))
    }
}

private final class PersonalizationSaveHookGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var entered = false
    private var released = false
    private var injectedError: Error?
    private var enterWaiter: CheckedContinuation<Void, Never>?

    func enterAndWait() throws {
        let waiter: CheckedContinuation<Void, Never>?
        condition.lock()
        entered = true
        waiter = enterWaiter
        enterWaiter = nil
        condition.unlock()

        waiter?.resume()

        condition.lock()
        while !released {
            condition.wait()
        }
        let error = injectedError
        condition.unlock()
        if let error {
            throw error
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { continuation in
            condition.lock()
            if entered {
                condition.unlock()
                continuation.resume()
            } else {
                enterWaiter = continuation
                condition.unlock()
            }
        }
    }

    func resume(error: Error? = nil) {
        condition.lock()
        injectedError = error
        released = true
        condition.broadcast()
        condition.unlock()
    }
}
