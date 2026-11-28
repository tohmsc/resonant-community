import Foundation

/// Tests Voice Dispatch routing, planning, target safety guards, command JSON parsing,
/// and route replay evaluation without executing mutating UI automation.
@MainActor
struct DispatchHarnessSuite: HarnessSuite {
    let id = "dispatch"
    let title = "Voice Dispatch & Command Routing"
    let description = "Verifies DispatchRouteResolver, DispatchPlanner, DispatchTargetGuard, DispatchCommandActionParser, and DispatchRouteReplayEvaluator."

    func run(context: HarnessRunContext) async -> HarnessSuiteResult {
        await HarnessCaseRunner.executeSuite(
            id: id,
            title: title,
            description: description,
            context: context,
            cases: [
                HarnessCase("command_action_parser", "DispatchCommandActionParser JSON & fenced responses") {
                    try runParserCase()
                },
                HarnessCase("target_guard_safety", "DispatchTargetGuard sensitive field blocking & AX match verification") {
                    try runTargetGuardCase()
                },
                HarnessCase("route_replay_and_test_runner", "DispatchRouteReplayEvaluator + DispatchTestRunner dry-run") {
                    try await runReplayAndRunnerCase()
                },
            ]
        )
    }

    private func runParserCase() throws -> HarnessCaseOutcome {
        let rawJSON = """
        ```json
        {"action":"type_text","text":"Ship the release","app_hint":"Slack"}
        ```
        """
        let parsed = try DispatchCommandActionParser.parse(rawJSON)
        let urlAction = try DispatchCommandActionParser.parse(#"{"action":"open_url","url":"https://github.com"}"#)
        var rejectedUnknown = false
        do {
            _ = try DispatchCommandActionParser.parse(#"{"action":"delete_disk"}"#)
        } catch {
            rejectedUnknown = true
        }

        let matchedTypeText: Bool = {
            if case .typeText(let text, let hint) = parsed {
                return text == "Ship the release" && hint == "Slack"
            }
            return false
        }()
        let matchedURL: Bool = {
            if case .openURL(let url) = urlAction {
                return url == "https://github.com"
            }
            return false
        }()

        return HarnessCaseOutcome(
            summary: "Parsed type_text & open_url actions and rejected unknown action",
            assertions: [
                HarnessAssertionResult(name: "parsed_fenced_type_text", passed: matchedTypeText, expected: "Ship the release / Slack", actual: "\(parsed)"),
                HarnessAssertionResult(name: "parsed_open_url", passed: matchedURL, expected: "https://github.com", actual: "\(urlAction)"),
                HarnessAssertionResult(name: "rejected_unknown_action", passed: rejectedUnknown, expected: "true", actual: "\(rejectedUnknown)"),
            ]
        )
    }

    private func runTargetGuardCase() throws -> HarnessCaseOutcome {
        var sensitiveSurface = DispatchSurfaceFingerprint()
        sensitiveSurface.appName = "1Password"
        sensitiveSurface.bundleId = "com.agilebits.onepassword7"
        sensitiveSurface.axRole = "AXTextField"
        sensitiveSurface.axSubrole = "AXSecureTextField"
        sensitiveSurface.axIsSensitiveInput = true

        let sensitiveEval = DispatchTargetGuard.evaluate(
            action: .typeText(text: "secret", appHint: nil),
            binding: nil,
            currentSurface: sensitiveSurface
        )

        var normalSurface = DispatchSurfaceFingerprint()
        normalSurface.appName = "Slack"
        normalSurface.bundleId = "com.tinyspeck.slackmacgap"
        normalSurface.axRole = "AXTextArea"
        normalSurface.axTitleToken = "Message #general"
        normalSurface.axIsSensitiveInput = false

        let normalEval = DispatchTargetGuard.evaluate(
            action: .openURL(url: "https://github.com"),
            binding: nil,
            currentSurface: normalSurface
        )

        return HarnessCaseOutcome(
            summary: "DispatchTargetGuard blocked sensitive field (\(sensitiveEval.check.summary)) and allowed non-AX open_url",
            assertions: [
                HarnessAssertionResult(name: "blocks_sensitive_field", passed: !sensitiveEval.allowed, expected: "allowed=false", actual: "allowed=\(sensitiveEval.allowed)"),
                HarnessAssertionResult(name: "allows_non_ax_action", passed: normalEval.allowed, expected: "allowed=true", actual: "allowed=\(normalEval.allowed)"),
            ]
        )
    }

    private func runReplayAndRunnerCase() async throws -> HarnessCaseOutcome {
        let sandbox = try HarnessSandbox(name: "dispatch-replay")
        defer { sandbox.cleanup() }
        let store = try await sandbox.makeDataStore()
        let learningStore = DispatchLearningStore(storageURL: sandbox.fileURL("dispatch-learning.json"))

        let scenarios = [
            DispatchRouteReplayScenario(
                id: "open_github",
                name: "Open GitHub URL",
                command: "open https://github.com",
                preferredAction: .openURL(url: "https://github.com"),
                preferredSource: .deterministicLocal,
                expectation: DispatchRouteExpectation(
                    source: .deterministicLocal,
                    action: .openURL(requiredFragments: ["github.com"])
                )
            )
        ]
        let evalResults = await DispatchRouteReplayEvaluator.evaluate(scenarios)
        let allEvalPassed = evalResults.allSatisfy(\.passed)

        let router = CommandRouter()

        let runnerResult = await DispatchTestRunner.run(
            args: [
                "command": .string("reply here that I can do it tomorrow"),
                "context": .object([
                    "app_name": .string("Google Chrome"),
                    "bundle_id": .string("com.google.Chrome"),
                    "surface_kind": .string("email"),
                    "field_kind": .string("reply"),
                    "browser_url": .string("https://mail.google.com/mail/u/0/#inbox/FMfcgzExample"),
                    "target": .object([
                        "role": .string("AXTextArea"),
                        "placeholder_token": .string("reply-field"),
                        "frame_bucket": .string("10:10:8:2")
                    ])
                ]),
                "expect": .object([
                    "route_id": .string("active.text"),
                    "source": .string("deterministic_local"),
                    "action": .string("type_text"),
                    "text": .string("I can do it tomorrow"),
                    "app_hint": .string("Google Chrome")
                ]),
                "execute": .bool(false),
                "cloud_fallback": .bool(false),
            ],
            commandRouter: router,
            learningStore: learningStore,
            defaultCloudFallbackEnabled: false
        )
        let passedDryRun = runnerResult.payload.objectValue?["passed"]?.boolValue ?? false

        return HarnessCaseOutcome(
            summary: "Replay evaluator passed \(evalResults.filter(\.passed).count)/\(evalResults.count) scenario(s); dry-run passed=\(passedDryRun)",
            assertions: [
                HarnessAssertionResult(name: "replay_scenarios_passed", passed: allEvalPassed, expected: "true", actual: "\(allEvalPassed)"),
                HarnessAssertionResult(name: "dry_run_runner_succeeded", passed: !runnerResult.isError && passedDryRun, expected: "passed=true", actual: "isError=\(runnerResult.isError), passed=\(passedDryRun)"),
            ]
        )
    }
}
