import Observation
import ResonantSync
import SwiftUI
import UIKit

/// Lightweight observable bridge owned by `KeyboardViewController` so SwiftUI updates
/// reactively from App Group state and Darwin wake-up signals with minimal memory overhead.
@MainActor
@Observable
final class KeyboardSessionModel {
    private(set) var sharedState: SharedDictationState
    private(set) var isWarmAlive: Bool = false
    private(set) var lastInsertedText: String = ""
    private(set) var hasFullAccess: Bool = false
    private(set) var needsInputModeSwitchKey: Bool = true
    private(set) var statusBannerOverride: String?
    /// Tracks whether this keyboard instance initiated a push-to-talk hold so releasing it
    /// reliably stops dictation even before the async IPC heartbeat updates `sharedState.isListening`.
    private(set) var activeHoldInitiated: Bool = false

    @ObservationIgnored private let ipc: SharedDictationIPC
    @ObservationIgnored private let darwinObserver = DarwinNotificationObserver()
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var lastDeliveredSequenceID: Int
    private var lastInsertedReadySequenceID: Int = 0
    @ObservationIgnored private var currentDocumentID: String = UUID().uuidString
    /// Immutable `(captureID, documentID)` captured when this keyboard initiated Start.
    /// A Stop issued after focus moves to another document cancels instead of routing there.
    @ObservationIgnored private var activeCaptureID: UUID?
    @ObservationIgnored private var activeCaptureDocumentID: String?

    @ObservationIgnored var onInsertText: ((String) -> String)?
    @ObservationIgnored var onDeleteBackward: (() -> Void)?
    @ObservationIgnored var onVerifyUndoSuffix: ((String) -> Bool)?
    @ObservationIgnored var onNextKeyboard: (() -> Void)?

    init(ipc: SharedDictationIPC = .shared) {
        self.ipc = ipc
        let initial = ipc.readState()
        self.sharedState = initial
        self.isWarmAlive = initial.isWarmSessionAlive()
        self.lastInsertedReadySequenceID = UserDefaults(suiteName: ipc.appGroupID)?.integer(forKey: "insertedReadySequence") ?? 0
        self.lastDeliveredSequenceID = initial.transcriptSequenceID
    }

    var canUndoLastDictation: Bool {
        !lastInsertedText.isEmpty
    }

    /// Latest finished offline dictation saved in the App Group container by `ResonantMobile`,
    /// available for 1-tap insertion even if iOS later suspended the containing app.
    var readyTranscriptForInsert: String? {
        let trimmed = sharedState.readyForInsertTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, sharedState.readyForInsertSequenceID > 0 else { return nil }
        return trimmed
    }

    var canInsertReadyTranscript: Bool {
        hasFullAccess && !(isWarmAlive && (sharedState.isListening || sharedState.isTranscribing)) && hasUninsertedReadyTranscript
    }

    var hasUninsertedReadyTranscript: Bool {
        readyTranscriptForInsert != nil
            && sharedState.readyForInsertSequenceID > lastInsertedReadySequenceID
    }

    func startObserving(hasFullAccess: Bool, needsInputModeSwitchKey: Bool, documentID: String) {
        self.hasFullAccess = hasFullAccess
        self.needsInputModeSwitchKey = needsInputModeSwitchKey
        self.currentDocumentID = documentID
        refreshState(deliverPendingTranscript: false)

        darwinObserver.removeAll()
        darwinObserver.observe(.stateChanged) { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshState(deliverPendingTranscript: false)
            }
        }
        darwinObserver.observe(.sessionWarmed) { [weak self] in
            Task { @MainActor [weak self] in
                self?.statusBannerOverride = nil
                self?.refreshState(deliverPendingTranscript: false)
            }
        }
        darwinObserver.observe(.sessionExpired) { [weak self] in
            Task { @MainActor [weak self] in
                self?.activeHoldInitiated = false
                self?.refreshState(deliverPendingTranscript: false)
            }
        }
        darwinObserver.observe(.transcriptReady) { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshState(deliverPendingTranscript: true)
            }
        }

        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshState(deliverPendingTranscript: true)
            }
        }
    }

    func stopObserving() {
        pollTimer?.invalidate()
        pollTimer = nil
        darwinObserver.removeAll()
        activeHoldInitiated = false
        activeCaptureID = nil
        activeCaptureDocumentID = nil
        clearUndoState()
    }

    func handleDocumentContextChanged(documentID: String) {
        if documentID != currentDocumentID {
            // If this keyboard started a capture in the previous document, cancel it so text
            // can never spill into the newly focused field.
            if let captureID = activeCaptureID,
               let originDoc = activeCaptureDocumentID,
               originDoc != documentID,
               (sharedState.isListening || activeHoldInitiated) {
                ipc.sendCommand(.cancel, captureID: captureID, documentID: originDoc)
            }
            currentDocumentID = documentID
            activeHoldInitiated = false
            activeCaptureID = nil
            activeCaptureDocumentID = nil
            clearUndoState()
        } else if !lastInsertedText.isEmpty, onVerifyUndoSuffix?(lastInsertedText) == false {
            // Selection or text moved away from our inserted dictation -> invalidate Undo.
            clearUndoState()
        }
    }

    func handlePrimaryMicTap() {
        // When the containing app is suspended/standby but a completed offline dictation is
        // waiting in the App Group container, 1 tap inserts it directly into the focused field.
        refreshState(deliverPendingTranscript: false)
        if canInsertReadyTranscript {
            insertReadyTranscript()
            return
        }
        guard ensureReadyForCommand() else { return }

        if sharedState.isListening || activeHoldInitiated {
            activeHoldInitiated = false
            sendStopOrCancelForCurrentDocument()
        } else if !sharedState.isTranscribing {
            startCaptureInCurrentDocument(isHold: false)
        }
    }

    func handleHoldBegan() {
        guard ensureReadyForCommand() else { return }
        if !sharedState.isListening && !sharedState.isTranscribing {
            startCaptureInCurrentDocument(isHold: true)
        }
    }

    func handleHoldEnded() {
        guard activeHoldInitiated || sharedState.isListening else { return }
        activeHoldInitiated = false
        sendStopOrCancelForCurrentDocument()
    }

    func cancelDictation() {
        activeHoldInitiated = false
        let captureID = activeCaptureID ?? sharedState.activeCaptureID ?? UUID()
        let docID = activeCaptureDocumentID ?? currentDocumentID
        activeCaptureID = nil
        activeCaptureDocumentID = nil
        ipc.sendCommand(.cancel, captureID: captureID, documentID: docID)
    }

    /// Inserts the latest completed offline dictation stored in the App Group container.
    /// Works even when iOS has suspended `ResonantMobile` in the background.
    @discardableResult
    func insertReadyTranscript() -> Bool {
        refreshState(deliverPendingTranscript: false)
        guard canInsertReadyTranscript, let text = readyTranscriptForInsert else { return false }
        insertDictatedTranscript(text)
        lastInsertedReadySequenceID = sharedState.readyForInsertSequenceID
        UserDefaults(suiteName: ipc.appGroupID)?.set(lastInsertedReadySequenceID, forKey: "insertedReadySequence")
        statusBannerOverride = nil
        return true
    }

    private func startCaptureInCurrentDocument(isHold: Bool) {
        let captureID = UUID()
        activeCaptureID = captureID
        activeCaptureDocumentID = currentDocumentID
        activeHoldInitiated = isHold
        ipc.sendCommand(.start, captureID: captureID, documentID: currentDocumentID)
    }

    private func sendStopOrCancelForCurrentDocument() {
        // Case 1: This keyboard started the capture — enforce immutable documentID binding.
        if let boundCaptureID = activeCaptureID, let boundDoc = activeCaptureDocumentID {
            activeCaptureID = nil
            activeCaptureDocumentID = nil
            if boundDoc == currentDocumentID {
                ipc.sendCommand(.stop, captureID: boundCaptureID, documentID: boundDoc)
            } else {
                // Focus moved to a different document -> cancel rather than routing transcript here.
                ipc.sendCommand(.cancel, captureID: boundCaptureID, documentID: boundDoc)
            }
            return
        }

        // Case 2: User started active capture in ResonantMobile (`targetDocumentID == nil`) and
        // switched back to this app to stop & insert into the focused field.
        if let appCaptureID = sharedState.activeCaptureID {
            if let existingTargetDoc = sharedState.targetDocumentID, existingTargetDoc != currentDocumentID {
                // Capture belonged to a different text field — cancel safely.
                ipc.sendCommand(.cancel, captureID: appCaptureID, documentID: existingTargetDoc)
            } else {
                ipc.sendCommand(.stop, captureID: appCaptureID, documentID: currentDocumentID)
            }
        }
    }

    func insertLiteral(_ text: String) {
        _ = onInsertText?(text)
        clearUndoState()
    }

    func deleteBackward() {
        onDeleteBackward?()
        clearUndoState()
    }

    func undoLastDictation() {
        guard !lastInsertedText.isEmpty else { return }
        guard onVerifyUndoSuffix?(lastInsertedText) == true else {
            clearUndoState()
            return
        }
        let countToRemove = lastInsertedText.count
        for _ in 0..<countToRemove {
            onDeleteBackward?()
        }
        clearUndoState()
    }

    func advanceToNextKeyboard() {
        onNextKeyboard?()
    }

    // MARK: - Private

    private func ensureReadyForCommand() -> Bool {
        guard hasFullAccess else {
            statusBannerOverride = "Enable Allow Full Access in iOS Settings › Keyboards › Resonant Voice (100% offline)."
            return false
        }
        refreshState(deliverPendingTranscript: false)
        guard isWarmAlive else {
            // App Review §4.4.1 compliant: do not invoke private/selector openURL from a keyboard extension.
            statusBannerOverride = "Open Resonant › Sync › Start Dictating to capture offline, then return here to insert."
            return false
        }
        statusBannerOverride = nil
        return true
    }

    private func clearUndoState() {
        lastInsertedText = ""
    }

    private func refreshState(deliverPendingTranscript: Bool) {
        let next = ipc.readState()
        sharedState = next
        isWarmAlive = next.isWarmSessionAlive()
        if !isWarmAlive {
            activeHoldInitiated = false
            activeCaptureID = nil
            activeCaptureDocumentID = nil
        }

        if deliverPendingTranscript,
           next.transcriptSequenceID > lastDeliveredSequenceID {
            lastDeliveredSequenceID = next.transcriptSequenceID
            // Only insert into the exact document that initiated/owned this capture.
            guard next.finalCaptureID != nil, next.finalDocumentID == currentDocumentID else { return }
            let text = next.finalTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                insertDictatedTranscript(text)
            }
        }
    }

    private func insertDictatedTranscript(_ text: String) {
        let inserted = onInsertText?(text) ?? text
        lastInsertedText = inserted
    }
}

/// Custom iOS keyboard extension (`com.apple.keyboard-service`) communicating 100% offline
/// with the containing `ResonantMobile` app over App Group authenticated commands and Darwin signals.
final class KeyboardViewController: UIInputViewController {
    private let model = KeyboardSessionModel()
    private var hostingController: UIHostingController<KeyboardRootView>?
    private var heightConstraint: NSLayoutConstraint?

    /// Comfortable one-handed height in portrait; trimmed in landscape so the host app keeps room.
    private var preferredKeyboardHeight: CGFloat {
        traitCollection.verticalSizeClass == .compact ? 200 : 262
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        model.onInsertText = { [weak self] text in
            self?.insertWithSmartSpacing(text) ?? text
        }
        model.onDeleteBackward = { [weak self] in
            self?.textDocumentProxy.deleteBackward()
        }
        model.onVerifyUndoSuffix = { [weak self] expectedSuffix in
            guard let before = self?.textDocumentProxy.documentContextBeforeInput else {
                return false
            }
            return before.hasSuffix(expectedSuffix)
        }
        model.onNextKeyboard = { [weak self] in
            self?.advanceToNextInputMode()
        }

        let rootView = KeyboardRootView(model: model)
        let hosting = UIHostingController(rootView: rootView)
        hosting.view.backgroundColor = .clear
        hosting.view.translatesAutoresizingMaskIntoConstraints = false

        addChild(hosting)
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        // Documented way to size a custom keyboard: a height constraint on the input view.
        let height = view.heightAnchor.constraint(equalToConstant: preferredKeyboardHeight)
        height.priority = UILayoutPriority(999)
        height.isActive = true
        heightConstraint = height
        hosting.didMove(toParent: self)
        hostingController = hosting
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let target = preferredKeyboardHeight
        if let heightConstraint, heightConstraint.constant != target {
            heightConstraint.constant = target
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        model.startObserving(
            hasFullAccess: hasFullAccess,
            needsInputModeSwitchKey: needsInputModeSwitchKey,
            documentID: textDocumentProxy.documentIdentifier.uuidString
        )
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        model.stopObserving()
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        model.handleDocumentContextChanged(documentID: textDocumentProxy.documentIdentifier.uuidString)
    }

    override func selectionDidChange(_ textInput: (any UITextInput)?) {
        super.selectionDidChange(textInput)
        model.handleDocumentContextChanged(documentID: textDocumentProxy.documentIdentifier.uuidString)
    }

    private func insertWithSmartSpacing(_ text: String) -> String {
        let proxy = textDocumentProxy
        if text == " " || text == "\n" || text == "." || text == "," || text == "?" || text == "!" {
            proxy.insertText(text)
            return text
        }

        let needsLeadingSpace: Bool
        if let before = proxy.documentContextBeforeInput, let lastChar = before.last {
            needsLeadingSpace = !lastChar.isWhitespace && lastChar != "(" && lastChar != "[" && lastChar != "\""
        } else {
            needsLeadingSpace = false
        }

        let payload = needsLeadingSpace ? " \(text)" : text
        proxy.insertText(payload)
        return payload
    }
}
