import Accessibility
import Foundation

enum PersonalizationDisclosureCopy {
    static let localMemory = "Learned memory is stored on this Mac. Cloud cleanup can use structured writing preferences without sending raw correction snippets."
    static let cloudExamples = "Corrections stay local by default. When enabled, cloud cleanup may send up to three prior correction snippets from this Mac with limited automatic redaction."
    static let deviceLocalConsent = "This opt-in applies only to this Mac and is cleared when HIPAA Mode is enabled."
    static let hipaaDisabled = "Unavailable while HIPAA Mode is on. Turn off HIPAA Mode, then opt in again if you want to share correction snippets."
}

enum PersonalizationSettingsCopy {
    static let writingHabitsTitle = "Writing Habits"
    static let eligibleTermsMetric = "eligible learned terms"
    static let eligibleHabitsMetric = "eligible writing habits"
    static let eligibleFormattingMetric = "eligible formatting rules"
    static let readbackCoverageTitle = "Readback coverage"
    static let observedNoEditTitle = "Observed no-edit"
    static let outcomesNotStarted = "Local outcome tracking is waiting for app setup."
    static let outcomesSettingUp = "Setting up local outcome tracking."
    static let outcomesRetrying = "Retrying local outcome tracking."
    static let outcomesLocalStorageNotReady = "Local storage is not ready, so local outcome tracking is unavailable."
    static let outcomesBootstrapUnavailable = "Local outcome tracking could not start from local storage."
    static let outcomesLoadingSummary = "Local outcome tracking is ready. Loading its current summary."
    static let outcomesEmpty = "No local delivery outcomes have been recorded yet."
    static let eligibleOutcomesEmpty = "No readback-eligible paste deliveries have been recorded yet."
    static let coverageExplanation = "Readback coverage is observable results divided by all readback-eligible paste deliveries, including pending attempts."
    static let noEditExplanation = "Observed no-edit is unchanged results divided by observable unchanged plus corrected results. It does not measure improvement."

    static func outcomesUnavailable(
        for setupState: PersonalizationOutcomeSetupState
    ) -> String {
        switch setupState {
        case .notStarted:
            outcomesNotStarted
        case .settingUp:
            outcomesSettingUp
        case .available:
            outcomesLoadingSummary
        case .unavailable(.localStorageNotReady):
            outcomesLocalStorageNotReady
        case .unavailable(.outcomeBootstrapUnavailable):
            outcomesBootstrapUnavailable
        }
    }
}

enum PersonalizationSettingsOperationStatus: Equatable {
    case idle
    case refreshCompleted(Date)
    case resetConfirmation
    case resetCompleted
}

enum PersonalizationSettingsSnapshotPurpose: Equatable {
    case initial
    case manual
    case userMutation
    case runtime
    case outcomeSetup

    fileprivate var showsProgress: Bool {
        switch self {
        case .initial, .manual, .userMutation:
            true
        case .runtime, .outcomeSetup:
            false
        }
    }
}

struct PersonalizationSettingsSnapshotRequest: Equatable {
    fileprivate let generation: UInt64
    fileprivate let purpose: PersonalizationSettingsSnapshotPurpose
}

struct PersonalizationSettingsResetRequest: Equatable {
    fileprivate let generation: UInt64
}

struct PersonalizationSettingsOutcomeRecoveryRequest: Equatable {
    fileprivate let generation: UInt64
}

enum PersonalizationSettingsAccessibilityAnnouncement: Equatable {
    case refreshCompleted
    case resetCompleted

    var text: String {
        switch self {
        case .refreshCompleted:
            "Personalization updated."
        case .resetCompleted:
            "Personalization memory reset."
        }
    }
}

struct PersonalizationSettingsSnapshotCompletion: Equatable {
    let announcement: PersonalizationSettingsAccessibilityAnnouncement?
}

struct PersonalizationSettingsPresentationState: Equatable {
    private(set) var operationStatus: PersonalizationSettingsOperationStatus = .idle
    private(set) var isResetArmed = false
    private(set) var isResetInProgress = false
    private(set) var isOutcomeRecoveryInProgress = false

    private var nextGeneration: UInt64 = 0
    private var currentSnapshotGeneration: UInt64?
    private var foregroundSnapshotGeneration: UInt64?
    private var resetGeneration: UInt64?
    private var outcomeRecoveryGeneration: UInt64?

    var disclosureText: String {
        PersonalizationDisclosureCopy.localMemory
    }

    var isRefreshing: Bool {
        foregroundSnapshotGeneration != nil
            || isResetInProgress
            || isOutcomeRecoveryInProgress
    }

    mutating func beginSnapshotRequest(
        _ purpose: PersonalizationSettingsSnapshotPurpose
    ) -> PersonalizationSettingsSnapshotRequest? {
        guard !isResetInProgress, !isOutcomeRecoveryInProgress else { return nil }

        let generation = advanceGeneration()
        currentSnapshotGeneration = generation
        foregroundSnapshotGeneration = purpose.showsProgress ? generation : nil
        return PersonalizationSettingsSnapshotRequest(
            generation: generation,
            purpose: purpose
        )
    }

    mutating func completeSnapshotRequest(
        _ request: PersonalizationSettingsSnapshotRequest,
        capturedAt: Date
    ) -> PersonalizationSettingsSnapshotCompletion? {
        if foregroundSnapshotGeneration == request.generation {
            foregroundSnapshotGeneration = nil
        }

        guard currentSnapshotGeneration == request.generation,
              !isResetInProgress
        else { return nil }
        currentSnapshotGeneration = nil

        switch request.purpose {
        case .initial:
            if operationStatus == .idle {
                operationStatus = .refreshCompleted(capturedAt)
            }
            return PersonalizationSettingsSnapshotCompletion(announcement: nil)
        case .manual:
            isResetArmed = false
            operationStatus = .refreshCompleted(capturedAt)
            return PersonalizationSettingsSnapshotCompletion(
                announcement: .refreshCompleted
            )
        case .userMutation:
            isResetArmed = false
            operationStatus = .refreshCompleted(capturedAt)
            return PersonalizationSettingsSnapshotCompletion(announcement: nil)
        case .runtime, .outcomeSetup:
            return PersonalizationSettingsSnapshotCompletion(announcement: nil)
        }
    }

    mutating func abandonSnapshotRequest(
        _ request: PersonalizationSettingsSnapshotRequest
    ) {
        if foregroundSnapshotGeneration == request.generation {
            foregroundSnapshotGeneration = nil
        }
        if currentSnapshotGeneration == request.generation {
            currentSnapshotGeneration = nil
        }
    }

    mutating func armReset() {
        guard !isResetInProgress, !isOutcomeRecoveryInProgress else { return }
        invalidateSnapshotRequests()
        isResetArmed = true
        operationStatus = .resetConfirmation
    }

    mutating func beginReset() -> PersonalizationSettingsResetRequest? {
        guard isResetArmed, !isResetInProgress, !isOutcomeRecoveryInProgress else {
            return nil
        }

        invalidateSnapshotRequests()
        let generation = advanceGeneration()
        resetGeneration = generation
        isResetArmed = false
        isResetInProgress = true
        return PersonalizationSettingsResetRequest(generation: generation)
    }

    func canCompleteReset(_ request: PersonalizationSettingsResetRequest) -> Bool {
        isResetInProgress && resetGeneration == request.generation
    }

    mutating func completeReset(
        _ request: PersonalizationSettingsResetRequest
    ) -> PersonalizationSettingsAccessibilityAnnouncement? {
        guard canCompleteReset(request) else { return nil }

        resetGeneration = nil
        isResetInProgress = false
        operationStatus = .resetCompleted
        return .resetCompleted
    }

    mutating func beginOutcomeRecovery() -> PersonalizationSettingsOutcomeRecoveryRequest? {
        guard !isResetInProgress, !isOutcomeRecoveryInProgress else { return nil }

        invalidateSnapshotRequests()
        let generation = advanceGeneration()
        outcomeRecoveryGeneration = generation
        isOutcomeRecoveryInProgress = true
        return PersonalizationSettingsOutcomeRecoveryRequest(generation: generation)
    }

    func canCompleteOutcomeRecovery(
        _ request: PersonalizationSettingsOutcomeRecoveryRequest
    ) -> Bool {
        isOutcomeRecoveryInProgress
            && outcomeRecoveryGeneration == request.generation
    }

    mutating func completeOutcomeRecovery(
        _ request: PersonalizationSettingsOutcomeRecoveryRequest
    ) -> Bool {
        guard canCompleteOutcomeRecovery(request) else { return false }
        outcomeRecoveryGeneration = nil
        isOutcomeRecoveryInProgress = false
        return true
    }

    private mutating func advanceGeneration() -> UInt64 {
        nextGeneration &+= 1
        return nextGeneration
    }

    private mutating func invalidateSnapshotRequests() {
        _ = advanceGeneration()
        currentSnapshotGeneration = nil
        foregroundSnapshotGeneration = nil
    }
}

enum PersonalizationSettingsOutcomeRecoveryResult: Equatable {
    case unavailable(PersonalizationOutcomeSetupState)
    case available(PersonalizationControlsSnapshot)
}

@MainActor
struct PersonalizationSettingsDataActions {
    private let loadControlsSnapshot: () async -> PersonalizationControlsSnapshot
    private let retryOutcomeSetup: () async -> PersonalizationOutcomeSetupState

    init(
        loadControlsSnapshot: @escaping () async -> PersonalizationControlsSnapshot,
        retryOutcomeSetup: @escaping () async -> PersonalizationOutcomeSetupState
    ) {
        self.loadControlsSnapshot = loadControlsSnapshot
        self.retryOutcomeSetup = retryOutcomeSetup
    }

    func refreshSnapshot() async -> PersonalizationControlsSnapshot {
        await loadControlsSnapshot()
    }

    func recoverOutcomes() async -> PersonalizationSettingsOutcomeRecoveryResult {
        let state = await retryOutcomeSetup()
        guard state == .available else {
            return .unavailable(state)
        }
        return .available(await loadControlsSnapshot())
    }
}

@MainActor
struct PersonalizationSettingsAccessibilityAnnouncer {
    private let postValue: (String) -> Void

    init(postValue: @escaping (String) -> Void) {
        self.postValue = postValue
    }

    func post(_ announcement: PersonalizationSettingsAccessibilityAnnouncement) {
        postValue(announcement.text)
    }

    static let system = PersonalizationSettingsAccessibilityAnnouncer { text in
        AccessibilityNotification.Announcement(text).post()
    }
}

enum PersonalizationOutcomePresentation {
    static func rate(_ rate: PersonalizationOutcomeRate) -> String {
        guard rate.denominator > 0 else { return "—" }
        return "\(rate.numerator) / \(rate.denominator) (\(Int((rate.value * 100).rounded()))%)"
    }

    static func surfaceLabel(_ surface: PersonalizationOutcomeSurface) -> String {
        switch surface {
        case .email: return "Email"
        case .chat: return "Chat"
        case .social: return "Social"
        case .code: return "Code"
        case .docs: return "Documents"
        case .task: return "Tasks"
        case .browser: return "Browser"
        case .search: return "Search"
        case .terminal: return "Terminal"
        case .finder: return "Finder"
        case .form: return "Forms"
        case .other: return "Other"
        case .unknown: return "Unknown surface"
        }
    }
}
