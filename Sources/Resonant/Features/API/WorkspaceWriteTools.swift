import Foundation

/// MCP tools that act on the user's Mac. They run only inside the app, which
/// installs `WorkspaceTools.onWriteToolCall` at launch.
enum WorkspaceWriteTool: String, CaseIterable, Sendable {
    case typeText = "type_text"
    case openURL = "open_url"
    case openApp = "open_app"
    case notifyUser = "notify_user"
    case recordNotificationHint = "record_notification_hint"
    case runCommand = "run_command"
}

@MainActor
struct WorkspaceWriteToolHandler {
    let executor: DesktopActionExecutor
    let notchCoordinator: NotchCoordinator
    let ambientContextCollector: AmbientContextCollector

    func handle(_ tool: WorkspaceWriteTool, args: [String: JSONValue]) async -> WorkspaceToolCallResult {
        switch tool {
        case .typeText:
            let text = args["text"]?.stringValue ?? ""
            return await run(.typeText(text: text, appHint: args["app_hint"]?.stringValue), as: tool)
        case .openURL:
            return await run(.openURL(args["url"]?.stringValue ?? ""), as: tool)
        case .openApp:
            return await run(.openApp(name: args["name"]?.stringValue ?? ""), as: tool)
        case .notifyUser:
            let message = args["message"]?.stringValue ?? ""
            notchCoordinator.showNotice(.init(title: message))
            return WorkspaceToolCallResult(
                toolName: tool.rawValue,
                payload: .object(["status": .string("notified"), "message": .string(message)]),
                isError: false
            )
        case .recordNotificationHint:
            return recordNotificationHint(args: args)
        case .runCommand:
            return await runCommand(args["command"]?.stringValue ?? "")
        }
    }

    private func run(_ action: DesktopAction, as tool: WorkspaceWriteTool) async -> WorkspaceToolCallResult {
        let result = await executor.execute(action)
        return WorkspaceToolCallResult(
            toolName: tool.rawValue,
            payload: .object([
                "status": .string(result.success ? "success" : "failed"),
                "summary": .string(result.summary),
                "detail": result.detail.map { .string($0) } ?? .null
            ]),
            isError: !result.success
        )
    }

    private func runCommand(_ command: String) async -> WorkspaceToolCallResult {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return runCommandResult(success: false, feedback: "I didn't hear a command.")
        }
        guard let action = DesktopCommandParser.action(for: trimmed) else {
            return runCommandResult(success: false, feedback: "No local action matched.")
        }
        let result = await executor.execute(action)
        return runCommandResult(
            success: result.success,
            feedback: result.success ? result.summary : "Failed: \(result.summary)"
        )
    }

    private func runCommandResult(success: Bool, feedback: String) -> WorkspaceToolCallResult {
        WorkspaceToolCallResult(
            toolName: WorkspaceWriteTool.runCommand.rawValue,
            payload: .object([
                "status": .string(success ? "success" : "failed"),
                "feedback": .string(feedback)
            ]),
            isError: !success
        )
    }

    private func recordNotificationHint(args: [String: JSONValue]) -> WorkspaceToolCallResult {
        let toolName = WorkspaceWriteTool.recordNotificationHint.rawValue
        guard let appName = args["app_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !appName.isEmpty else {
            return WorkspaceToolCallResult(
                toolName: toolName,
                payload: .object(["message": .string("Missing required parameter: app_name")]),
                isError: true
            )
        }
        let title = args["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = args["body"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard title?.isEmpty == false || body?.isEmpty == false else {
            return WorkspaceToolCallResult(
                toolName: toolName,
                payload: .object(["message": .string("Provide at least one of title or body")]),
                isError: true
            )
        }
        let receivedAt = args["received_at"]?.stringValue.flatMap(WorkspaceQueryEngine.parseDate) ?? Date()
        ambientContextCollector.recordNotificationHint(
            AmbientContextCollector.NotificationHint(
                appName: appName,
                bundleId: args["bundle_id"]?.stringValue,
                title: title?.isEmpty == false ? title : nil,
                body: body?.isEmpty == false ? body : nil,
                url: args["url"]?.stringValue,
                receivedAt: receivedAt
            )
        )
        return WorkspaceToolCallResult(
            toolName: toolName,
            payload: .object([
                "status": .string("recorded"),
                "app": .string(appName)
            ]),
            isError: false
        )
    }
}
