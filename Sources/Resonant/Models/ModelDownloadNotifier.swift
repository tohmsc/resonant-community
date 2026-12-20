import Foundation
import UserNotifications

enum ModelPreparationFailurePhase: Equatable, Sendable {
    case download
    case load
}

/// Outcome emitted when `ModelRegistry.prepareActive` finishes (successfully,
/// with an error, or via cancellation).
struct ModelPreparationCompletion: Equatable, Sendable {
    let modelID: String
    let modelDisplayName: String
    let source: ModelPreparationSource
    let didDownload: Bool
    let wasCancelled: Bool
    let failedPhase: ModelPreparationFailurePhase?
    let errorMessage: String?

    init(
        modelID: String,
        modelDisplayName: String,
        source: ModelPreparationSource,
        didDownload: Bool,
        wasCancelled: Bool,
        failedPhase: ModelPreparationFailurePhase? = nil,
        errorMessage: String?
    ) {
        self.modelID = modelID
        self.modelDisplayName = modelDisplayName
        self.source = source
        self.didDownload = didDownload
        self.wasCancelled = wasCancelled
        self.failedPhase = failedPhase
        self.errorMessage = errorMessage
    }

    var succeeded: Bool {
        errorMessage == nil && !wasCancelled
    }
}

/// The notch, bottom pill, and menu bar render issues from message strings, so
/// model-download messages and the parsers that recognize them live together here.
enum DictationModelDownloadGuidance {
    struct DownloadingInfo: Equatable, Sendable {
        let modelName: String?
        let percent: Int?
        let recentlyChosen: Bool
    }

    struct LoadingInfo: Equatable, Sendable {
        let modelName: String?
        let recentlyChosen: Bool
    }

    private static let newModelPrefix = "New model "
    private static let genericNewModelSubject = "Your new model"
    private static let genericModelSubject = "Speech model"
    private static let stillDownloadingMarker = " is still downloading"
    private static let notDownloadedStartingMarker = " isn't downloaded yet — starting download now"
    private static let finishingSetupMarker = " is finishing setup"
    private static let downloadFailedMarker = " failed to download"
    private static let setupFailedMarker = " couldn't finish setup"
    private static let downloadingSuffix = ". You can't dictate until it finishes — please wait, and we'll notify you when it's done."
    private static let loadingNotifySuffix = ". Please wait — we'll notify you as soon as it's ready."
    private static let loadingWaitSuffix = ". Dictation will work as soon as it is ready."

    /// Strips a trailing "(Beta)" suffix and trims whitespace so notifications
    /// and notch headers stay concise.
    static func cleanModelName(_ displayName: String?) -> String? {
        guard let raw = displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let cleaned = raw.replacingOccurrences(
            of: #"\s*\(beta\)\s*$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func formattedSubject(modelName: String?, recentlyChosen: Bool) -> String {
        if let cleanedName = cleanModelName(modelName) {
            return recentlyChosen ? "\(newModelPrefix)\(cleanedName)" : cleanedName
        }
        return recentlyChosen ? genericNewModelSubject : genericModelSubject
    }

    static func startingDownloadMessage(modelName: String?, recentlyChosen: Bool) -> String {
        let subject = formattedSubject(modelName: modelName, recentlyChosen: recentlyChosen)
        return "\(subject)\(notDownloadedStartingMarker). You can't dictate until it finishes, and we'll notify you when it's done."
    }

    static func isStartingDownload(_ message: String) -> Bool {
        message.contains(notDownloadedStartingMarker)
    }

    static func downloadingMessage(
        modelName: String?,
        progress: Double?,
        recentlyChosen: Bool
    ) -> String {
        let subject = formattedSubject(modelName: modelName, recentlyChosen: recentlyChosen)

        let percentText: String
        if let progress, progress.isFinite {
            let pct = Int((min(max(progress, 0), 1) * 100).rounded())
            percentText = (pct > 0 && pct < 100) ? " (\(pct)%)" : ""
        } else {
            percentText = ""
        }

        return "\(subject)\(stillDownloadingMarker)\(percentText)\(downloadingSuffix)"
    }

    static func parseDownloading(_ message: String) -> DownloadingInfo? {
        guard let markerRange = message.range(of: stillDownloadingMarker) else {
            return nil
        }

        let rawSubject = String(message[..<markerRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let recentlyChosen: Bool
        let modelName: String?
        if rawSubject == genericNewModelSubject {
            recentlyChosen = true
            modelName = nil
        } else if rawSubject.hasPrefix(newModelPrefix) {
            recentlyChosen = true
            modelName = cleanModelName(String(rawSubject.dropFirst(newModelPrefix.count)))
        } else if rawSubject == genericModelSubject || rawSubject.isEmpty {
            recentlyChosen = false
            modelName = nil
        } else {
            recentlyChosen = false
            modelName = cleanModelName(rawSubject)
        }

        let remainder = message[markerRange.upperBound...]
        var percent: Int?
        if remainder.hasPrefix(" ("),
           let closeParen = remainder.firstIndex(of: ")") {
            let inside = remainder[remainder.index(remainder.startIndex, offsetBy: 2)..<closeParen]
            if inside.hasSuffix("%"),
               let parsed = Int(inside.dropLast()),
               (1...99).contains(parsed) {
                percent = parsed
            }
        }

        return DownloadingInfo(
            modelName: modelName,
            percent: percent,
            recentlyChosen: recentlyChosen
        )
    }

    static func notchTitle(for info: DownloadingInfo) -> String {
        let base: String
        if let modelName = info.modelName {
            base = "\(modelName) is still downloading"
        } else {
            base = info.recentlyChosen ? "New model still downloading" : "Model still downloading"
        }
        if let percent = info.percent {
            return "\(base) · \(percent)%"
        }
        return base
    }

    static func notchDetail(for info: DownloadingInfo) -> String {
        if info.recentlyChosen {
            return "Can't dictate until your new model finishes. Please wait — we'll notify you when it's done."
        }
        return "Can't dictate until the download finishes. Please wait — we'll notify you when it's done."
    }

    static func loadingMessage(modelName: String?, recentlyChosen: Bool) -> String {
        let cleanedName = cleanModelName(modelName)
        let subject: String
        if let cleanedName {
            subject = recentlyChosen ? "\(newModelPrefix)\(cleanedName)" : cleanedName
        } else {
            subject = recentlyChosen ? genericNewModelSubject : genericModelSubject
        }
        let suffix = recentlyChosen ? loadingNotifySuffix : loadingWaitSuffix
        return "\(subject)\(finishingSetupMarker)\(suffix)"
    }

    static func parseLoading(_ message: String) -> LoadingInfo? {
        guard let markerRange = message.range(of: finishingSetupMarker) else {
            return nil
        }

        let rawSubject = String(message[..<markerRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let recentlyChosen: Bool
        let modelName: String?
        if rawSubject == genericNewModelSubject {
            recentlyChosen = true
            modelName = nil
        } else if rawSubject.hasPrefix(newModelPrefix) {
            recentlyChosen = true
            modelName = cleanModelName(String(rawSubject.dropFirst(newModelPrefix.count)))
        } else if rawSubject == genericModelSubject || rawSubject.isEmpty {
            recentlyChosen = false
            modelName = nil
        } else {
            recentlyChosen = false
            modelName = cleanModelName(rawSubject)
        }

        return LoadingInfo(modelName: modelName, recentlyChosen: recentlyChosen)
    }

    static func loadingNotchTitle(for info: LoadingInfo) -> String {
        if let modelName = info.modelName {
            return "\(modelName) is finishing setup"
        }
        return info.recentlyChosen ? "Finishing new model setup" : "Loading local model"
    }

    static func loadingNotchDetail(for info: LoadingInfo) -> String {
        if info.recentlyChosen {
            return "Please wait — we'll notify you as soon as it's ready to dictate."
        }
        return "Dictation will work as soon as it is ready."
    }

    static func preparationFailedMessage(
        modelName: String?,
        phase: ModelPreparationFailurePhase,
        errorMessage: String
    ) -> String {
        let name = cleanModelName(modelName) ?? genericModelSubject
        let marker = phase == .download ? downloadFailedMarker : setupFailedMarker
        return "\(name)\(marker): \(errorMessage)"
    }

    static func parsePreparationFailurePhase(_ message: String) -> ModelPreparationFailurePhase? {
        let lowered = message.lowercased()
        if lowered.contains(downloadFailedMarker) {
            return .download
        }
        if lowered.contains(setupFailedMarker) {
            return .load
        }
        return nil
    }

    /// True when the message describes a wait-for-download/load state that
    /// should be cleared from the menu bar if preparation is cancelled.
    static func isWaitingMessage(_ message: String) -> Bool {
        parseDownloading(message) != nil || parseLoading(message) != nil || isStartingDownload(message)
    }
}

enum ModelDownloadNotificationDecision: Equatable, Sendable {
    case none
    case notifyReady(
        modelDisplayName: String,
        didDownload: Bool,
        showNotchBanner: Bool,
        deliverSystemNotification: Bool
    )
    case notifyFailed(
        modelDisplayName: String,
        phase: ModelPreparationFailurePhase,
        errorMessage: String,
        showNotchBanner: Bool,
        deliverSystemNotification: Bool
    )
}

/// Decides when a completed model preparation should notify the user.
enum ModelDownloadNotificationPolicy {
    static func decide(
        completion: ModelPreparationCompletion,
        wasUserWaiting: Bool,
        onboardingCompleted: Bool,
        isActiveModel: Bool
    ) -> ModelDownloadNotificationDecision {
        guard !completion.wasCancelled, isActiveModel else { return .none }
        guard onboardingCompleted || wasUserWaiting else { return .none }

        let displayName = DictationModelDownloadGuidance.cleanModelName(completion.modelDisplayName)
            ?? "Speech model"
        let showNotchBanner = completion.source != .appLaunch
        // Never spring the macOS notification permission dialog during onboarding;
        // an in-app banner still covers a user who pressed the hotkey early.
        let deliverSystemNotification = onboardingCompleted

        if completion.succeeded {
            let shouldNotify = wasUserWaiting
                || (onboardingCompleted && completion.didDownload && completion.source == .settings)
            guard shouldNotify else { return .none }
            return .notifyReady(
                modelDisplayName: displayName,
                didDownload: completion.didDownload,
                showNotchBanner: showNotchBanner,
                deliverSystemNotification: deliverSystemNotification
            )
        }

        guard wasUserWaiting else { return .none }
        let message = completion.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let phase = completion.failedPhase ?? (completion.didDownload ? .download : .load)
        return .notifyFailed(
            modelDisplayName: displayName,
            phase: phase,
            errorMessage: (message?.isEmpty == false ? message! : "Preparation failed."),
            showNotchBanner: showNotchBanner,
            deliverSystemNotification: deliverSystemNotification
        )
    }
}

/// Posts macOS UserNotifications when a dictation model finishes downloading
/// (or fails after the user was asked to wait).
@MainActor
final class ModelDownloadNotifier {

    nonisolated static let requestIdentifier = "model_download_status_notice_request"

    nonisolated static func handlesNotification(identifier: String) -> Bool {
        identifier == requestIdentifier
    }

    nonisolated static func readyNotificationContent(
        modelDisplayName: String,
        didDownload: Bool = true
    ) -> (title: String, body: String) {
        let name = DictationModelDownloadGuidance.cleanModelName(modelDisplayName) ?? "Speech model"
        let body = didDownload
            ? "Download finished — you can start dictating now."
            : "You can start dictating now."
        return (title: "\(name) is ready", body: body)
    }

    nonisolated static func failedNotificationContent(
        modelDisplayName: String,
        phase: ModelPreparationFailurePhase,
        errorMessage: String
    ) -> (title: String, body: String) {
        let name = DictationModelDownloadGuidance.cleanModelName(modelDisplayName) ?? "Speech model"
        let title = phase == .download
            ? "\(name) download failed"
            : "\(name) couldn't finish setup"
        return (
            title: title,
            body: "Open Speech Models in Resonant to try again."
        )
    }

    @discardableResult
    func deliverModelReadyNotice(
        modelDisplayName: String,
        didDownload: Bool = true,
        shouldStillDeliver: @MainActor () -> Bool = { true }
    ) async -> Bool {
        let text = Self.readyNotificationContent(
            modelDisplayName: modelDisplayName,
            didDownload: didDownload
        )
        return await deliverNotice(
            title: text.title,
            body: text.body,
            kind: "model_download_ready",
            shouldStillDeliver: shouldStillDeliver
        )
    }

    @discardableResult
    func deliverModelPreparationFailedNotice(
        modelDisplayName: String,
        phase: ModelPreparationFailurePhase,
        errorMessage: String,
        shouldStillDeliver: @MainActor () -> Bool = { true }
    ) async -> Bool {
        let text = Self.failedNotificationContent(
            modelDisplayName: modelDisplayName,
            phase: phase,
            errorMessage: errorMessage
        )
        return await deliverNotice(
            title: text.title,
            body: text.body,
            kind: "model_download_failed",
            shouldStillDeliver: shouldStillDeliver
        )
    }

    private func deliverNotice(
        title: String,
        body: String,
        kind: String,
        shouldStillDeliver: @MainActor () -> Bool
    ) async -> Bool {
        guard AppRuntime.supportsUserNotifications else { return false }
        guard await requestAuthorizationIfNeeded(shouldStillDeliver: shouldStillDeliver) else { return false }
        // Revalidate after the async authorization check/prompt: if the user
        // switched models or quit while the prompt was open, never post a stale
        // notice or overwrite a newer status notification.
        guard shouldStillDeliver() else { return false }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["kind": kind]

        let request = UNNotificationRequest(
            identifier: Self.requestIdentifier,
            content: content,
            trigger: nil
        )

        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.requestIdentifier])
        center.removeDeliveredNotifications(withIdentifiers: [Self.requestIdentifier])
        do {
            try await center.add(request)
            return true
        } catch {
            return false
        }
    }

    private func requestAuthorizationIfNeeded(
        shouldStillDeliver: @MainActor () -> Bool
    ) async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await notificationSettings(for: center)
        guard shouldStillDeliver() else { return false }

        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .denied:
            return false
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }

    private func notificationSettings(for center: UNUserNotificationCenter) async -> UNNotificationSettings {
        await withCheckedContinuation { continuation in
            center.getNotificationSettings { settings in
                continuation.resume(returning: settings)
            }
        }
    }
}
