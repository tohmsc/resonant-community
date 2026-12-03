import AppKit
import Foundation

/// Dispatches Command Mode (`Fn + Shift`) prompts to either a configured
/// `CommandWebhookDestination` or a local app via `AIClientLauncher`.
@MainActor
final class CommandDispatcher {
    let webhookSender: CommandWebhookSender

    init(webhookSender: CommandWebhookSender = CommandWebhookSender()) {
        self.webhookSender = webhookSender
    }

    func dispatch(
        prompt: String,
        explicitBotId: String? = nil,
        explicitFolderPath: String? = nil,
        settings: SettingsManager,
        context: CommandExecutionContext? = nil,
        copyFallbackOnFailure: Bool = true,
        deliveryId: UUID = UUID(),
        callbackURL: String? = nil,
        callbackToken: String? = nil,
        onEvent: @Sendable (CommandStreamEvent) -> Void = { _ in }
    ) async -> AIClientLauncher.LaunchOutcome {
        let route = settings.resolveCommandRoute(
            prompt: prompt,
            explicitBotId: explicitBotId,
            explicitFolderPath: explicitFolderPath
        )

        guard !route.effectivePrompt.isEmpty else {
            return AIClientLauncher.LaunchOutcome(
                opened: false,
                clientId: route.botId,
                clientName: route.matchedWebhook?.name ?? route.botId,
                method: "empty",
                copiedToClipboard: false,
                message: "No command text provided."
            )
        }

        if let webhook = (route.matchedWebhook
            ?? settings.aiCommandWebhooks.first(where: { CommandWebhookDestination.isValidID($0.id) && $0.id == route.botId })),
           CommandWebhookDestination.isValidID(webhook.id)
        {
            guard webhook.enabled else {
                var copied = false
                if copyFallbackOnFailure {
                    Self.copyToPasteboard(route.effectivePrompt)
                    copied = true
                }
                return AIClientLauncher.LaunchOutcome(
                    opened: false,
                    clientId: webhook.id,
                    clientName: webhook.name,
                    method: "webhook",
                    copiedToClipboard: copied,
                    message: copied
                        ? "\(webhook.name) is disabled. Copied command to clipboard."
                        : "\(webhook.name) is disabled.",
                    deliveredPrompt: false
                )
            }

            let secret = CommandWebhookSecretStore.read(for: webhook.id)
            let extraHeaders = CommandWebhookSecretStore.readExtraHeaders(for: webhook.id)
            if !webhook.extraHeaderNames.isEmpty && extraHeaders.isEmpty {
                var copied = false
                if copyFallbackOnFailure {
                    Self.copyToPasteboard(route.effectivePrompt)
                    copied = true
                }
                let base = "Saved headers for \(webhook.name) could not be read from Keychain."
                return AIClientLauncher.LaunchOutcome(
                    opened: false,
                    clientId: webhook.id,
                    clientName: webhook.name,
                    method: "webhook",
                    copiedToClipboard: copied,
                    message: copied ? "\(base) Copied to clipboard." : base,
                    deliveredPrompt: false
                )
            }
            var effectiveContext = context ?? CommandExecutionContext()
            if effectiveContext.folderPath == nil {
                effectiveContext.folderPath = route.folderPath
            }

            let summary = await webhookSender.sendStreaming(
                destination: webhook,
                prompt: route.effectivePrompt,
                secret: secret,
                extraHeaders: extraHeaders,
                hipaaMode: settings.hipaaMode,
                context: effectiveContext,
                deliveryId: deliveryId,
                callbackURL: callbackURL,
                callbackToken: callbackToken,
                onEvent: onEvent
            )

            if summary.ok {
                let methodTag = summary.isAsyncAck ? "webhook-async" : "webhook"
                let message = summary.replyText != nil ? "\(webhook.name) replied." : summary.message
                return AIClientLauncher.LaunchOutcome(
                    opened: true,
                    clientId: webhook.id,
                    clientName: webhook.name,
                    method: methodTag,
                    copiedToClipboard: false,
                    message: message,
                    replyText: summary.replyText,
                    steps: summary.steps,
                    deliveredPrompt: true
                )
            }

            var copied = false
            let isCancelled = summary.message.lowercased().contains("cancelled")
            if copyFallbackOnFailure && !isCancelled {
                Self.copyToPasteboard(route.effectivePrompt)
                copied = true
            }
            return AIClientLauncher.LaunchOutcome(
                opened: false,
                clientId: webhook.id,
                clientName: webhook.name,
                method: "webhook",
                copiedToClipboard: copied,
                message: copied ? "\(summary.message) Copied to clipboard." : summary.message,
                replyText: nil,
                steps: summary.steps,
                deliveredPrompt: false
            )
        }

        return AIClientLauncher.open(
            clientId: route.botId,
            prompt: route.effectivePrompt,
            folderPath: route.folderPath
        )
    }

    private static func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
