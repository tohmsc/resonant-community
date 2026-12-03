import Defaults
import Foundation
import SwiftData

/// Canonical workspace tool registry shared by MCP and in-app model adapters.
/// Adapters own protocol-specific formatting; this layer owns names, schemas,
/// argument parsing, and structured data lookup.
@MainActor
enum WorkspaceTools {
    nonisolated private static let fromProp: [String: JSONValue] = [
        "type": .string("string"),
        "description": .string("Start of date range. Accepts YYYY-MM-DD, ISO8601, or relative: 'today', 'yesterday', '3d', '2w', '1m'. Overrides 'days' when set.")
    ]

    nonisolated private static let toProp: [String: JSONValue] = [
        "type": .string("string"),
        "description": .string("End of date range (same formats as 'from'). Defaults to now.")
    ]

    nonisolated static let allTools: [WorkspaceTool] = [
        WorkspaceTool(
            name: "search",
            description: "Search across all dictations, memos, meetings, and journals. Supports multi-word queries (all terms must match), quoted phrases, and relevance ranking. Use `type: \"journal\"` to restrict to journal entries, `type: \"dictation\"`/`\"memo\"`/`\"meeting\"`/`\"ambient\"` for other kinds. Results sorted by relevance score.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Search query. Multiple words use AND logic. Use quotes for exact phrases: '\"project update\" slack'")
                    ]),
                    "type": .object([
                        "type": .string("string"),
                        "enum": .array([.string("dictation"), .string("memo"), .string("meeting"), .string("ambient"), .string("journal")]),
                        "description": .string("Filter by entry type. Omit to search all types.")
                    ]),
                    "app": .object([
                        "type": .string("string"),
                        "description": .string("Filter dictation results by app name (e.g. 'Slack', 'VS Code').")
                    ]),
                    "days": .object([
                        "type": .string("integer"),
                        "description": .string("Limit search to the last N days. Defaults to 30. Ignored if 'from' is set.")
                    ]),
                    "from": .object(fromProp),
                    "to": .object(toProp),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum results to return. Defaults to 20.")
                    ])
                ]),
                "required": .array([.string("query")])
            ])
        ),
        WorkspaceTool(
            name: "recent_activity",
            description: "Get recent dictations, memos, and meetings, grouped chronologically with app context. Use 'from'/'to' for precise date ranges or 'hours' for simple lookback.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "hours": .object([
                        "type": .string("integer"),
                        "description": .string("Look back N hours. Defaults to 24. Ignored if 'from' is set.")
                    ]),
                    "from": .object(fromProp),
                    "to": .object(toProp),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum items to return. Defaults to 50.")
                    ])
                ])
            ])
        ),
        WorkspaceTool(
            name: "get_meeting",
            description: "Get a specific meeting's full transcript (including immutable original transcript when refined) and notes by ID or exact title.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object([
                        "type": .string("string"),
                        "description": .string("Meeting UUID")
                    ]),
                    "title": .object([
                        "type": .string("string"),
                        "description": .string("Meeting title. Exact match, case-insensitive.")
                    ])
                ])
            ])
        ),
        WorkspaceTool(
            name: "save_meeting_refinement",
            description: "Save a refined meeting transcript (and optional updated summary or speaker aliases) from your own local AI or agent while keeping the immutable original transcript untouched in the vault (.original.md).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object([
                        "type": .string("string"),
                        "description": .string("Meeting UUID to refine.")
                    ]),
                    "refined_transcript": .object([
                        "type": .string("string"),
                        "description": .string("Complete refined transcript body using '**Speaker** (HH:MM:SS)\\nUtterance text' format.")
                    ]),
                    "summary": .object([
                        "type": .string("string"),
                        "description": .string("Optional updated markdown meeting summary grounded in the transcript.")
                    ]),
                    "speaker_aliases": .object([
                        "type": .string("object"),
                        "description": .string("Optional map of speaker storage keys (e.g. 'you', 'them', 'participant_1') to display names.")
                    ]),
                    "model": .object([
                        "type": .string("string"),
                        "description": .string("Optional label of the local AI model or agent that produced this refinement (e.g. 'Ollama llama3.2', 'Claude MCP').")
                    ])
                ]),
                "required": .array([.string("id"), .string("refined_transcript")])
            ])
        ),
        WorkspaceTool(
            name: "get_journal",
            description: "Get the journal summary for a specific date, including activity blocks, topics, and accomplishments.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "date": .object([
                        "type": .string("string"),
                        "description": .string("Date: YYYY-MM-DD, 'today', 'yesterday', or relative like '3d'. Defaults to today.")
                    ])
                ])
            ])
        ),
        WorkspaceTool(
            name: "list_meetings",
            description: "List recent meetings with their metadata (date, duration, app, organizer, participants, calendar source). Use get_meeting to fetch transcripts and full meeting context. Filter by organizer or attendee to find meetings involving specific people.",
            inputSchema: listSchema(extra: [
                "organizer": .object([
                    "type": .string("string"),
                    "description": .string("Filter by organizer name (substring, case-insensitive).")
                ]),
                "attendee": .object([
                    "type": .string("string"),
                    "description": .string("Filter by attendee name (substring match against any attendee, case-insensitive).")
                ])
            ], defaultDays: 7, defaultLimit: 20, limitDescription: "Maximum meetings to return. Defaults to 20.")
        ),
        WorkspaceTool(
            name: "list_dictations",
            description: "List recent dictations with full app/window context (app name, window title, URL, code file, Slack recipient).",
            inputSchema: listSchema(extra: [
                "app": .object([
                    "type": .string("string"),
                    "description": .string("Filter by app name (e.g. 'Slack', 'VS Code'). Omit for all apps.")
                ])
            ], defaultDays: 7, defaultLimit: 50, limitDescription: "Maximum dictations to return. Defaults to 50.")
        ),
        WorkspaceTool(
            name: "get_dictation",
            description: "Get a specific dictation by ID, including full text, raw transcript, app context, window title, URL, selected text, and delivered text.",
            inputSchema: idSchema(description: "Dictation UUID")
        ),
        WorkspaceTool(
            name: "list_memos",
            description: "List recent voice memos with titles and summaries.",
            inputSchema: listSchema(extra: [:], defaultDays: 30, defaultLimit: 50, limitDescription: "Maximum memos to return. Defaults to 50.")
        ),
        WorkspaceTool(
            name: "get_memo",
            description: "Get a specific memo by ID, including full text, title, distilled summary, and duration.",
            inputSchema: idSchema(description: "Memo UUID")
        ),
        WorkspaceTool(
            name: "ambient_timeline",
            description: "Get a timeline of screen activity from ambient context capture. Shows which apps were active, window titles, URLs, browser tabs, clipboard content, and dwell times. Requires ambient context to be enabled.",
            inputSchema: ambientListSchema(defaultDays: 1, defaultLimit: 100)
        ),
        WorkspaceTool(
            name: "ambient_app_usage",
            description: "Get aggregated app usage statistics from ambient context. Shows total dwell time and switch count per app for the given period.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "days": .object([
                        "type": .string("integer"),
                        "description": .string("Look back N days. Defaults to 1. Ignored if 'from' is set.")
                    ]),
                    "from": .object(fromProp),
                    "to": .object(toProp)
                ])
            ])
        ),
        WorkspaceTool(
            name: "ambient_search",
            description: "Search ambient context snapshots by keyword. Searches across app names, window titles, URLs, visible text, clipboard, and browser tabs.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Search query. Multiple words use AND logic.")
                    ]),
                    "days": .object([
                        "type": .string("integer"),
                        "description": .string("Look back N days. Defaults to 7. Ignored if 'from' is set.")
                    ]),
                    "from": .object(fromProp),
                    "to": .object(toProp),
                    "app": .object([
                        "type": .string("string"),
                        "description": .string("Filter by app name (e.g. 'Chrome', 'VS Code').")
                    ]),
                    "url_host": .object([
                        "type": .string("string"),
                        "description": .string("Filter to results whose browser URL host contains this substring (e.g. 'github.com').")
                    ]),
                    "window_substring": .object([
                        "type": .string("string"),
                        "description": .string("Filter to results whose window title contains this substring (case-insensitive).")
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum results to return. Defaults to 20.")
                    ])
                ]),
                "required": .array([.string("query")])
            ])
        ),
        WorkspaceTool(
            name: "list_apps",
            description: "List apps seen in ambient context with total dwell time and switch counts. Use this to answer 'what apps did I use today/this week'.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "days": .object([
                        "type": .string("integer"),
                        "description": .string("Look back N days. Defaults to 1. Ignored if 'from' is set.")
                    ]),
                    "from": .object(fromProp),
                    "to": .object(toProp)
                ])
            ])
        ),
        WorkspaceTool(
            name: "list_journals",
            description: "List recent journal entries (date + summary + block count). Use get_journal to fetch full content for a specific date.",
            inputSchema: listSchema(extra: [:], defaultDays: 7, defaultLimit: 30, limitDescription: "Maximum journal entries to return. Defaults to 30.")
        ),
        WorkspaceTool(
            name: "get_ambient_snapshot",
            description: "Get the single most recent ambient context snapshot - what the user is (or was just) doing right now. Returns app, window, URL, dwell, etc.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:])
            ])
        ),
        WorkspaceTool(
            name: "get_personalization_memory",
            description: "Read-only access to the user's locally learned personalization memory: vocabulary terms (names, acronyms, spoken forms, app/site/surface scopes), per-app/per-surface writing habits, and formatting preferences. Excludes suppressed items by default and never returns raw correction snippets or internal confidence/count metrics. Disabled while HIPAA Mode is enabled.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "app": .object([
                        "type": .string("string"),
                        "description": .string("Optional app bundle identifier to filter terms and writing habits (e.g. 'com.tinyspeck.slackmacgap', 'com.apple.mail').")
                    ]),
                    "surface": .object([
                        "type": .string("string"),
                        "enum": .array(SurfaceKind.allCases.map { .string($0.rawValue) }),
                        "description": .string("Optional surface kind filter (e.g. 'email', 'chat', 'code', 'docs').")
                    ]),
                    "include_suppressed": .object([
                        "type": .string("boolean"),
                        "description": .string("Include terms and formatting rules the user turned off or suppressed. Defaults to false.")
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum items to return per category. Defaults to 50 (max 200).")
                    ])
                ])
            ])
        ),
        WorkspaceTool(
            name: "memory_search",
            description: "Search Resonant's deterministic local Unified Memory FTS5 index across finalized Meetings, Dictations, and Memos with BM25 relevance ranking, exact byte-span citations, and untrusted-text quote framing. Disabled while HIPAA Mode is enabled. Returns an explicit status if the memory index is unavailable, paused, or rebuilding (never silently falls back).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Search query. All terms are safely literalized and matched with FTS5 BM25 ranking.")
                    ]),
                    "type": .object([
                        "type": .string("string"),
                        "enum": .array([.string("meeting"), .string("dictation"), .string("memo")]),
                        "description": .string("Optional single source type filter: 'meeting', 'dictation', or 'memo'.")
                    ]),
                    "types": .object([
                        "type": .string("array"),
                        "items": .object([
                            "type": .string("string"),
                            "enum": .array([.string("meeting"), .string("dictation"), .string("memo")])
                        ]),
                        "description": .string("Optional list of source types to include.")
                    ]),
                    "app": .object([
                        "type": .string("string"),
                        "description": .string("Optional app name filter (substring, case-insensitive).")
                    ]),
                    "speaker": .object([
                        "type": .string("string"),
                        "description": .string("Optional speaker label or key filter (substring, case-insensitive).")
                    ]),
                    "days": .object([
                        "type": .string("integer"),
                        "description": .string("Limit search to the last N days. Ignored if 'from' is set.")
                    ]),
                    "from": .object(fromProp),
                    "to": .object(toProp),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum results to return. Defaults to 20 (max 100).")
                    ])
                ]),
                "required": .array([.string("query")])
            ])
        ),
        WorkspaceTool(
            name: "list_commitments",
            description: "List Commitments extracted deterministically into Unified Memory (e.g. Meeting action items), computing Drift at read time (>14 days old or past due without Completion) and respecting dismissed overrides. Disabled while HIPAA Mode is enabled.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "status": .object([
                        "type": .string("string"),
                        "enum": .array([.string("open"), .string("drifting"), .string("completed"), .string("all")]),
                        "description": .string("Filter by status: 'open', 'drifting', 'completed', or 'all'. Defaults to 'all'.")
                    ]),
                    "owner": .object([
                        "type": .string("string"),
                        "enum": .array([.string("me"), .string("others"), .string("all")]),
                        "description": .string("Filter by owner: 'me', 'others', or 'all'. Defaults to 'all'.")
                    ]),
                    "person": .object([
                        "type": .string("string"),
                        "description": .string("Optional person name or email filter (substring, case-insensitive).")
                    ]),
                    "days": .object([
                        "type": .string("integer"),
                        "description": .string("Limit to Commitments observed within the last N days.")
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum Commitments to return. Defaults to 50 (max 200).")
                    ])
                ])
            ])
        ),
        WorkspaceTool(
            name: "memory_status",
            description: "Inspect Unified Memory index health: state ('ready', 'paused', 'rebuilding', 'unavailable'), workspace generation, schema and extractor versions, indexed counts by source type, Commitment counts, last reconciled timestamp, and coverage mode.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:])
            ])
        ),
        WorkspaceTool(
            name: "get_person_brief",
            description: "Build a bounded context packet (<= 2,000 tokens) for a resolved person in Unified Memory: canonical identity card with preserved alias key_origins, open/drifting commitments, and live-verified cited excerpts with untrusted-source framing. Returns explicit 'ambiguous' candidates when multiple distinct people match a query rather than merging homonyms. Disabled while HIPAA Mode is enabled and never silently falls back to legacy search.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Person name, email address, alias, or 'self'. Optional if entity_id is provided.")
                    ]),
                    "entity_id": .object([
                        "type": .string("string"),
                        "description": .string("Exact resolved person entity_id (e.g. 'person:email:alex@acme.com') to disambiguate homonyms.")
                    ]),
                    "max_tokens": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum serialized token budget (clamped to 512..2000; defaults to 2000). Enforces serialized UTF-8 bytes <= max_tokens so BPE token count never exceeds max_tokens; verified citations are reserved first.")
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum commitments/excerpts to consider before budget packing. Defaults to 20 (max 100).")
                    ]),
                    "days": .object([
                        "type": .string("integer"),
                        "description": .string("Limit commitments and excerpts to the last N days. Ignored if 'from' is set.")
                    ]),
                    "from": .object(fromProp),
                    "to": .object(toProp)
                ])
            ])
        ),
        WorkspaceTool(
            name: "get_topic_context",
            description: "Build a bounded context packet (<= 2,000 tokens) for a topic or company domain in Unified Memory: matched topic/domain entities, related resolved people, open/drifting commitments, and FTS5 BM25 live-verified cited excerpts with untrusted-source framing. Disabled while HIPAA Mode is enabled and never silently falls back to legacy search.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Topic label, company domain (e.g. 'acme.com'), or search phrase.")
                    ]),
                    "max_tokens": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum serialized token budget (clamped to 512..2000; defaults to 2000). Enforces serialized UTF-8 bytes <= max_tokens so BPE token count never exceeds max_tokens; verified citations are reserved first.")
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum commitments/excerpts to consider before budget packing. Defaults to 20 (max 100).")
                    ]),
                    "days": .object([
                        "type": .string("integer"),
                        "description": .string("Limit commitments and excerpts to the last N days. Ignored if 'from' is set.")
                    ]),
                    "from": .object(fromProp),
                    "to": .object(toProp)
                ]),
                "required": .array([.string("query")])
            ])
        ),

        // MARK: - Write tools (Dispatch)

        WorkspaceTool(
            name: "type_text",
            description: "Type text into the user's currently active application using Resonant's text delivery system. Supports any app with a text field.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "text": .object([
                        "type": .string("string"),
                        "description": .string("The text to type into the active app.")
                    ]),
                    "app_hint": .object([
                        "type": .string("string"),
                        "description": .string("Optional app name to target. If omitted, types into the frontmost app.")
                    ])
                ]),
                "required": .array([.string("text")])
            ])
        ),
        WorkspaceTool(
            name: "open_url",
            description: "Open a URL in the user's default browser.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "url": .object([
                        "type": .string("string"),
                        "description": .string("The URL to open.")
                    ])
                ]),
                "required": .array([.string("url")])
            ])
        ),
        WorkspaceTool(
            name: "open_app",
            description: "Open or switch to an application by name.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "name": .object([
                        "type": .string("string"),
                        "description": .string("The application name (e.g. 'Slack', 'VS Code', 'Safari').")
                    ])
                ]),
                "required": .array([.string("name")])
            ])
        ),
        WorkspaceTool(
            name: "notify_user",
            description: "Show a notification to the user via Resonant's notch overlay and optionally speak it aloud via TTS.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "message": .object([
                        "type": .string("string"),
                        "description": .string("The notification message to show.")
                    ]),
                    "speak": .object([
                        "type": .string("boolean"),
                        "description": .string("Whether to also speak the message via TTS. Defaults to false.")
                    ])
                ]),
                "required": .array([.string("message")])
            ])
        ),
        WorkspaceTool(
            name: "record_notification_hint",
            description: "Record a recent app notification hint so the next Dispatch command can resolve vague replies like 'reply to that'. Intended for local browser/app integrations.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "app_name": .object([
                        "type": .string("string"),
                        "description": .string("Name of the app or web service that emitted the notification, e.g. Slack, Discord, Gmail.")
                    ]),
                    "bundle_id": .object([
                        "type": .string("string"),
                        "description": .string("Optional native app bundle ID.")
                    ]),
                    "title": .object([
                        "type": .string("string"),
                        "description": .string("Optional notification title.")
                    ]),
                    "body": .object([
                        "type": .string("string"),
                        "description": .string("Optional notification body preview.")
                    ]),
                    "url": .object([
                        "type": .string("string"),
                        "description": .string("Optional URL associated with the notification or resulting browser thread/page.")
                    ]),
                    "received_at": .object([
                        "type": .string("string"),
                        "description": .string("Optional timestamp. Accepts ISO8601 or relative forms supported by Resonant. Defaults to now.")
                    ])
                ]),
                "required": .array([.string("app_name")])
            ])
        ),
        WorkspaceTool(
            name: "run_command",
            description: "Execute a voice command through Resonant's Dispatch system. The command will be processed by the LLM and the appropriate action will be taken.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "command": .object([
                        "type": .string("string"),
                        "description": .string("The command to execute, as if the user spoke it.")
                    ])
                ]),
                "required": .array([.string("command")])
            ])
        ),
        WorkspaceTool(
            name: "dispatch_capabilities",
            description: "Describe what Dispatch can do locally per app/operation, including whether a command is available, degraded to a local fallback, blocked pending target context, or requires an API integration.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "app": .object([
                        "type": .string("string"),
                        "enum": .array(["slack", "discord", "linear", "github", "devin", "browser"].map { .string($0) }),
                        "description": .string("Optional app filter.")
                    ])
                ])
            ])
        ),
        WorkspaceTool(
            name: "dispatch_test_run",
            description: "Run a Dispatch E2E debug scenario with optional injected context/snapshots. Defaults to dry-run routing; set execute=true to run the resolved command through the real Dispatch executor.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "command": .object([
                        "type": .string("string"),
                        "description": .string("The command text to route or execute.")
                    ]),
                    "execute": .object([
                        "type": .string("boolean"),
                        "description": .string("Whether to execute the command. Defaults to false for route-only dry runs.")
                    ]),
                    "cloud_fallback": .object([
                        "type": .string("boolean"),
                        "description": .string("Override Dispatch cloud fallback for this test run. Defaults to current setting.")
                    ]),
                    "context": .object([
                        "type": .string("object"),
                        "description": .string("Optional injected current context: app_name, bundle_id, surface_kind, field_kind, browser_url, window_title, selected_text, focused_text, visible_snippets, target.")
                    ]),
                    "snapshots": .object([
                        "type": .string("array"),
                        "description": .string("Optional injected ambient snapshots. Each item may include app_name, bundle_id, window_title, browser_url, slack_recipient, visible_text_snippets, browser_tabs, notification.")
                    ]),
                    "expect": .object([
                        "type": .string("object"),
                        "description": .string("Optional assertions: route_id, intent, source, action/action_type, text, app_hint, url_contains, capability_status, execution_strategy, surface_app, fallback, requires_api, success.")
                    ])
                ]),
                "required": .array([.string("command")])
            ])
        ),
        WorkspaceTool(
            name: "dispatch_trial_next",
            description: "Start the next guided Dispatch trial and return the exact phrase the user should say. The spoken command trace will be appended to dispatch_trials.jsonl.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "scenario_id": .object([
                        "type": .string("string"),
                        "description": .string("Optional scenario id to start instead of the next scenario in the queue.")
                    ]),
                    "include_sensitive": .object([
                        "type": .string("boolean"),
                        "description": .string("Include raw trial diagnostics and log path. The spoken phrase is always returned. Defaults to false.")
                    ])
                ])
            ])
        ),
        WorkspaceTool(
            name: "dispatch_trial_outcome",
            description: "Mark the active or most recent guided Dispatch trial with the user's observed outcome.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "trial_id": .object([
                        "type": .string("string"),
                        "description": .string("Optional UUID of the trial to mark. Defaults to active or latest trial.")
                    ]),
                    "outcome": .object([
                        "type": .string("string"),
                        "enum": .array(DispatchTrialOutcome.allCases.map { .string($0.rawValue) }),
                        "description": .string("Observed outcome: worked, wrong_app, wrong_target, nothing_happened, too_slow, bad_transcript, silent_failure, mic_failed, other.")
                    ]),
                    "notes": .object([
                        "type": .string("string"),
                        "description": .string("Optional short note about what happened.")
                    ]),
                    "include_sensitive": .object([
                        "type": .string("boolean"),
                        "description": .string("Include raw trial prompt, transcript, diagnostic messages, and log path in the returned trial. Defaults to false.")
                    ])
                ]),
                "required": .array([.string("outcome")])
            ])
        ),
        WorkspaceTool(
            name: "dispatch_trials",
            description: "Inspect guided Dispatch trial state, recent trial traces, scenario queue, and the JSONL log path.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum recent trials to return. Defaults to 20.")
                    ]),
                    "include_scenarios": .object([
                        "type": .string("boolean"),
                        "description": .string("Include the guided scenario queue. Defaults to true.")
                    ]),
                    "include_sensitive": .object([
                        "type": .string("boolean"),
                        "description": .string("Include raw trial prompt, transcript, diagnostic messages, and log path. Defaults to false.")
                    ])
                ])
            ])
        ),
        WorkspaceTool(
            name: "dispatch_traces",
            description: "Inspect recent stage-by-stage Dispatch command traces: transcript received, route selected, action started, execution result, verification, learning, and finish status.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum trace events to return. Defaults to 50.")
                    ]),
                    "include_sensitive": .object([
                        "type": .string("boolean"),
                        "description": .string("Include raw command text, URLs, window titles, and diagnostic evidence. Defaults to false.")
                    ])
                ])
            ])
        ),
        WorkspaceTool(
            name: "dispatch_log",
            description: "Inspect recent Dispatch route decisions, outcomes, corrections, and whether learned bindings were used.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum log entries to return. Defaults to 20.")
                    ]),
                    "include_sensitive": .object([
                        "type": .string("boolean"),
                        "description": .string("Include raw command text and diagnostic strings. Defaults to false.")
                    ])
                ])
            ])
        ),
        WorkspaceTool(
            name: "dispatch_bindings",
            description: "Inspect learned Dispatch command-to-surface bindings and their reward scores.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum learned bindings to return. Defaults to 20.")
                    ]),
                    "include_sensitive": .object([
                        "type": .string("boolean"),
                        "description": .string("Include raw learned command patterns and target labels. Defaults to false.")
                    ])
                ])
            ])
        ),
        WorkspaceTool(
            name: "dispatch_replay_fixtures",
            description: "Export recent Dispatch logs as replay/eval scenarios. Redacted by default; set include_sensitive=true for runnable local fixtures.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum recent Dispatch logs to consider. Defaults to 20.")
                    ]),
                    "failures_only": .object([
                        "type": .string("boolean"),
                        "description": .string("Only export failed Dispatch attempts. Defaults to true.")
                    ]),
                    "include_sensitive": .object([
                        "type": .string("boolean"),
                        "description": .string("Include raw command text and action details so scenarios are runnable. Defaults to false.")
                    ])
                ])
            ])
        )
    ]

    /// Callback for write tool execution. Set by AppState when Dispatch is configured.
    static var onWriteToolCall: ((_ tool: String, _ args: [String: JSONValue]) async -> WorkspaceToolCallResult)?

    /// Reads whether HIPAA Mode is active from AppDefaults.suite so headless
    /// `--mcp` processes honor it without GUI SettingsManager state.
    static var isHIPAAModeEnabled: () -> Bool = { Defaults[.hipaaMode] }

    /// Resolves the Unified Memory storage paths for a given `DataStore`.
    /// Tests can override this to point at an isolated directory.
    static var memoryPathsResolver: (DataStore) -> MemoryStoragePaths = { dataStore in
        MemoryStoragePaths.resolve(forStoreURL: dataStore.resolvedStoreURL())
    }

    /// Injectable clock for read-time Drift calculation in Unified Memory tools.
    static var memoryClock: @Sendable () -> Date = { Date() }

    /// Resolves the live `MemoryCitationResolver` for bounded context packets.
    /// Defaults to verifying against the DataStore's SwiftData container.
    static var memoryCitationResolverFactory: (DataStore) -> MemoryCitationResolver? = { dataStore in
        dataStore.container.map { MemoryCitationResolver(container: $0) }
    }

    /// Write tool names that require execution context (Dispatch).
    static let writeToolNames: Set<String> = [
        "type_text",
        "open_url",
        "open_app",
        "notify_user",
        "record_notification_hint",
        "run_command",
        "dispatch_test_run",
        "dispatch_trial_next",
        "dispatch_trial_outcome",
        "dispatch_trials",
        "dispatch_traces",
        "dispatch_log",
        "dispatch_bindings",
        "dispatch_replay_fixtures"
    ]

    static func handle(
        tool: String,
        arguments: [String: JSONValue]?,
        dataStore: DataStore
    ) async -> WorkspaceToolCallResult {
        let args = arguments ?? [:]

        // Route write tools to the Dispatch handler
        if writeToolNames.contains(tool) {
            guard let handler = onWriteToolCall else {
                return error(toolName: tool, "Dispatch not configured. Open the Resonant app and enable Dispatch in Settings -> Dictation.")
            }
            return await handler(tool, args)
        }

        let engine = WorkspaceQueryEngine(dataStore: dataStore)

        switch tool {
        case "search": return await handleSearch(args: args, engine: engine)
        case "recent_activity": return await handleRecentActivity(args: args, engine: engine)
        case "get_meeting": return await handleGetMeeting(args: args, engine: engine)
        case "save_meeting_refinement": return await saveMeetingRefinement(args: args, dataStore: dataStore)
        case "get_journal": return await handleGetJournal(args: args, engine: engine)
        case "list_meetings": return await handleListMeetings(args: args, engine: engine)
        case "list_dictations": return await handleListDictations(args: args, engine: engine)
        case "get_dictation": return await handleGetDictation(args: args, engine: engine)
        case "list_memos": return await handleListMemos(args: args, engine: engine)
        case "get_memo": return await handleGetMemo(args: args, engine: engine)
        case "ambient_timeline": return await handleAmbientTimeline(args: args, engine: engine)
        case "ambient_app_usage", "list_apps": return await handleAmbientAppUsage(tool: tool, args: args, engine: engine)
        case "ambient_search": return await handleAmbientSearch(args: args, engine: engine)
        case "list_journals": return await handleListJournals(args: args, engine: engine)
        case "get_ambient_snapshot": return await handleGetAmbientSnapshot(args: args, engine: engine)
        case "get_personalization_memory": return await handleGetPersonalizationMemory(args: args, engine: engine)
        case "memory_search": return await handleMemorySearch(args: args, dataStore: dataStore)
        case "list_commitments": return await handleListCommitments(args: args, dataStore: dataStore)
        case "memory_status": return await handleMemoryStatus(dataStore: dataStore)
        case "get_person_brief": return await handleGetPersonBrief(args: args, dataStore: dataStore)
        case "get_topic_context": return await handleGetTopicContext(args: args, dataStore: dataStore)
        case "dispatch_capabilities": return handleDispatchCapabilities(args: args)
        default:
            return error(toolName: tool, "Unknown tool: \(tool)")
        }
    }

    private static func handleSearch(args: [String: JSONValue], engine: WorkspaceQueryEngine) async -> WorkspaceToolCallResult {
        guard let query = args["query"]?.stringValue, !query.isEmpty else {
            return error(toolName: "search", "Missing required parameter: query")
        }

        let params = WorkspaceQueryEngine.SearchParams(
            query: query,
            type: args["type"]?.stringValue,
            days: args["days"]?.intValue,
            from: parseFrom(args),
            to: parseTo(args),
            limit: args["limit"]?.intValue ?? 20,
            app: args["app"]?.stringValue
        )
        let results = await engine.serializeSearchResults(engine.search(params))
        return success("search", [
            "query": .string(query),
            "results": .array(results.map(JSONValue.stringObject))
        ])
    }

    private static func handleRecentActivity(args: [String: JSONValue], engine: WorkspaceQueryEngine) async -> WorkspaceToolCallResult {
        let params = WorkspaceQueryEngine.RecentActivityParams(
            hours: args["hours"]?.intValue,
            from: parseFrom(args),
            to: parseTo(args),
            limit: args["limit"]?.intValue ?? 50
        )
        let iso = ISO8601DateFormatter()
        let items = await engine.recentActivity(params).map { item in
            JSONValue.object([
                "type": .string(item.type),
                "date": .string(iso.string(from: item.date)),
                "id": .string(item.id),
                "text": .string(item.text),
                "context": .string(item.context)
            ])
        }
        return success("recent_activity", ["items": .array(items)])
    }

    private static func handleGetMeeting(args: [String: JSONValue], engine: WorkspaceQueryEngine) async -> WorkspaceToolCallResult {
        let meeting: [String: Any]?
        if let idString = args["id"]?.stringValue, !idString.isEmpty {
            guard let id = UUID(uuidString: idString) else {
                return error(toolName: "get_meeting", "Invalid meeting ID")
            }
            meeting = await engine.getMeeting(id: id)
        } else if let title = args["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            meeting = await engine.getMeeting(title: title)
        } else {
            return error(toolName: "get_meeting", "Missing meeting identifier. Provide 'id' or 'title'.")
        }

        guard let meeting else {
            if let idString = args["id"]?.stringValue, !idString.isEmpty {
                return error(toolName: "get_meeting", "Meeting not found: \(idString)")
            }
            return error(toolName: "get_meeting", "Meeting not found for the provided title.")
        }
        return success("get_meeting", ["meeting": JSONValue(any: meeting)])
    }

    /// Testing seam invoked in `save_meeting_refinement` after the initial unlocked meeting lookup
    /// and immediately before acquiring `MeetingArtifactCoordinator`'s exclusive lock.
    static var beforeAcquireRefinementArtifactLockForTesting: (@Sendable () async -> Void)?

    /// Testing seam invoked in `save_meeting_refinement` after SwiftData commits the new
    /// `refinedTranscriptPath` and immediately before unlinking the superseded previous overlay.
    /// Throwing simulates a crash or failed unlink while leaving the pending-cleanup journal entry.
    static var beforeRemoveSupersededRefinedOverlayForTesting: (@Sendable (_ path: String) throws -> Void)?

    static func saveMeetingRefinement(
        args: [String: JSONValue],
        dataStore: DataStore,
        appSupportRoot: URL? = nil
    ) async -> WorkspaceToolCallResult {
        guard let idString = args["id"]?.stringValue, let meetingID = UUID(uuidString: idString) else {
            return error(toolName: "save_meeting_refinement", "Missing or invalid meeting ID.")
        }
        guard let refinedTranscript = args["refined_transcript"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !refinedTranscript.isEmpty else {
            return error(toolName: "save_meeting_refinement", "Missing required parameter: refined_transcript")
        }

        let resolvedAppSupportRoot = appSupportRoot ?? dataStore.resolvedAppSupportRoot()

        struct TargetMeeting: Sendable {
            let markdownPath: String?
            let originalTranscriptPath: String?
            let refinedTranscriptPath: String?
            let activeJSONLPath: String?
        }

        let descriptor = FetchDescriptor<MeetingEntry>(
            predicate: #Predicate { $0.id == meetingID }
        )
        let initialTargets = await dataStore.fetchMappedInBackground(descriptor) { entry in
            TargetMeeting(
                markdownPath: entry.markdownPath,
                originalTranscriptPath: entry.originalTranscriptPath,
                refinedTranscriptPath: entry.refinedTranscriptPath,
                activeJSONLPath: entry.activeJSONLPath
            )
        }
        guard let initialTarget = initialTargets.first(where: { $0.activeJSONLPath == nil }) else {
            return error(toolName: "save_meeting_refinement", "Meeting not found: \(idString)")
        }
        guard let initialMarkdownPath = initialTarget.markdownPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !initialMarkdownPath.isEmpty else {
            return error(toolName: "save_meeting_refinement", "Meeting has no transcript markdown file to refine.")
        }

        let modelLabel: String = {
            let raw = args["model"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return raw.isEmpty ? "Local AI (MCP / API)" : raw
        }()
        let summaryUpdate: String? = {
            let raw = args["summary"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return raw.isEmpty ? nil : raw
        }()
        let aliasUpdates: [String: String]? = {
            guard let object = args["speaker_aliases"]?.objectValue else { return nil }
            var map: [String: String] = [:]
            for (k, v) in object {
                if let str = v.stringValue {
                    map[k] = str
                }
            }
            let normalized = MeetingSpeakerAliasResolver.normalized(map)
            return normalized.isEmpty ? nil : normalized
        }()

        // Deterministic testing hook to exercise concurrent deletion/purge after initial lookup.
        if let beforeAcquireLock = beforeAcquireRefinementArtifactLockForTesting {
            await beforeAcquireLock()
        }

        struct LockedRefinementOutcome: Sendable {
            let errorResult: WorkspaceToolCallResult?
            let refinedPath: String?
            let originalPath: String?
        }

        let beforeRemoveSupersededHook = beforeRemoveSupersededRefinedOverlayForTesting
        let lockedOutcome: LockedRefinementOutcome
        do {
            lockedOutcome = try await MeetingArtifactCoordinator.withExclusiveLock(
                appSupportRoot: resolvedAppSupportRoot
            ) {
                // Re-verify the meeting still exists in SwiftData under the cross-process lock
                // before writing any overlay or immutable original file.
                let verifiedTargets = await dataStore.fetchMappedInBackground(descriptor) { entry in
                    TargetMeeting(
                        markdownPath: entry.markdownPath,
                        originalTranscriptPath: entry.originalTranscriptPath,
                        refinedTranscriptPath: entry.refinedTranscriptPath,
                        activeJSONLPath: entry.activeJSONLPath
                    )
                }
                guard let verifiedTarget = verifiedTargets.first(where: { $0.activeJSONLPath == nil }) else {
                    return LockedRefinementOutcome(
                        errorResult: error(toolName: "save_meeting_refinement", "Meeting not found: \(idString)"),
                        refinedPath: nil,
                        originalPath: nil
                    )
                }
                guard let markdownPath = verifiedTarget.markdownPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !markdownPath.isEmpty else {
                    return LockedRefinementOutcome(
                        errorResult: error(
                            toolName: "save_meeting_refinement",
                            "Meeting has no transcript markdown file to refine."
                        ),
                        refinedPath: nil,
                        originalPath: nil
                    )
                }

                let archiveWriter = ArchiveWriter(appSupportRoot: resolvedAppSupportRoot)
                let writeResult = await archiveWriter.writeRefinedMeetingTranscript(
                    markdownPath: markdownPath,
                    existingOriginalPath: verifiedTarget.originalTranscriptPath,
                    refinedTranscriptBody: refinedTranscript,
                    modelLabel: modelLabel
                )
                guard let refinedPath = writeResult.refinedRelativePath else {
                    return LockedRefinementOutcome(
                        errorResult: error(
                            toolName: "save_meeting_refinement",
                            "Failed to write refined transcript file."
                        ),
                        refinedPath: nil,
                        originalPath: nil
                    )
                }

                // Durably record any previous refinedTranscriptPath in the pending-cleanup journal
                // BEFORE committing the SwiftData update so a crash or failed unlink after commit
                // never orphans a superseded external overlay.
                let expectedPreviousRefinedPath = verifiedTarget.refinedTranscriptPath?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                var insertedJournalPath: String?
                if let prev = expectedPreviousRefinedPath, !prev.isEmpty, prev != refinedPath {
                    do {
                        let inserted = try await Task.detached(priority: .utility) {
                            try PendingRefinedOverlayCleanupJournal.record(
                                meetingID: meetingID,
                                path: prev,
                                appSupportRoot: resolvedAppSupportRoot
                            )
                        }.value
                        if inserted {
                            insertedJournalPath = prev
                        }
                    } catch {
                        _ = await archiveWriter.removeRefinedMeetingTranscript(refinedPath: refinedPath)
                        return LockedRefinementOutcome(
                            errorResult: self.error(
                                toolName: "save_meeting_refinement",
                                "Failed to record pending overlay cleanup journal."
                            ),
                            refinedPath: nil,
                            originalPath: nil
                        )
                    }
                }

                struct PersistedRefinementCommit: Sendable {
                    let committed: Bool
                    let previousRefinedPath: String?
                    let notFound: Bool
                }

                let originalPath = writeResult.originalRelativePath
                let updatedAt = Date()
                let commitResult: PersistedRefinementCommit = (await dataStore.performBackgroundWrite { context -> PersistedRefinementCommit in
                    var fetch = FetchDescriptor<MeetingEntry>(
                        predicate: #Predicate { $0.id == meetingID }
                    )
                    fetch.fetchLimit = 1
                    guard let persisted = try? context.fetch(fetch).first,
                          persisted.activeJSONLPath == nil else {
                        return PersistedRefinementCommit(committed: false, previousRefinedPath: nil, notFound: true)
                    }
                    let previousRefinedPath = persisted.refinedTranscriptPath
                    if let prev = previousRefinedPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !prev.isEmpty,
                       prev != refinedPath,
                       prev != expectedPreviousRefinedPath {
                        try PendingRefinedOverlayCleanupJournal.record(
                            meetingID: meetingID,
                            path: prev,
                            appSupportRoot: resolvedAppSupportRoot
                        )
                    }
                    if persisted.originalTranscriptPath == nil {
                        persisted.originalTranscriptPath = originalPath
                    }
                    persisted.refinedTranscriptPath = refinedPath
                    persisted.refinedTranscriptModel = modelLabel
                    persisted.refinedTranscriptUpdatedAt = updatedAt
                    if let summaryUpdate {
                        if persisted.hasPreRefinementSummaryBackup != true {
                            persisted.preRefinementSummary = persisted.summary
                            persisted.hasPreRefinementSummaryBackup = true
                        }
                        persisted.summary = summaryUpdate
                    }
                    if let aliasUpdates {
                        var merged = persisted.speakerAliases
                        for (key, value) in aliasUpdates {
                            merged[key] = value
                        }
                        persisted.speakerAliases = merged
                    }
                    return PersistedRefinementCommit(
                        committed: true,
                        previousRefinedPath: previousRefinedPath,
                        notFound: false
                    )
                }) ?? PersistedRefinementCommit(committed: false, previousRefinedPath: nil, notFound: false)

                guard commitResult.committed else {
                    // Remove the newly staged uncommitted overlay while leaving any previously
                    // committed refined transcript file untouched on disk, and roll back any
                    // journal entry inserted for this uncommitted transaction.
                    _ = await archiveWriter.removeRefinedMeetingTranscript(refinedPath: refinedPath)
                    if let insertedJournalPath {
                        await Task.detached(priority: .utility) {
                            try? PendingRefinedOverlayCleanupJournal.remove(
                                meetingID: meetingID,
                                path: insertedJournalPath,
                                appSupportRoot: resolvedAppSupportRoot
                            )
                        }.value
                    }
                    let message = commitResult.notFound
                        ? "Meeting not found: \(idString)"
                        : "Failed to persist meeting refinement to local database."
                    return LockedRefinementOutcome(
                        errorResult: error(toolName: "save_meeting_refinement", message),
                        refinedPath: nil,
                        originalPath: nil
                    )
                }

                // Only remove the prior refined overlay and update markdown summary AFTER SwiftData commits.
                // Prune the pending-cleanup journal entry ONLY after removing the old file succeeds (or gets ENOENT).
                if let previousRefinedPath = commitResult.previousRefinedPath?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !previousRefinedPath.isEmpty,
                   previousRefinedPath != refinedPath {
                    var removedPrevious = false
                    do {
                        try beforeRemoveSupersededHook?(previousRefinedPath)
                        removedPrevious = await archiveWriter.removeRefinedMeetingTranscript(
                            refinedPath: previousRefinedPath
                        )
                    } catch {
                        removedPrevious = false
                    }
                    if removedPrevious {
                        await Task.detached(priority: .utility) {
                            try? PendingRefinedOverlayCleanupJournal.remove(
                                meetingID: meetingID,
                                path: previousRefinedPath,
                                appSupportRoot: resolvedAppSupportRoot
                            )
                        }.value
                    }
                }
                if let summaryUpdate {
                    _ = await archiveWriter.rewriteMeetingSummary(
                        markdownPath: markdownPath,
                        newSummary: summaryUpdate
                    )
                }

                return LockedRefinementOutcome(
                    errorResult: nil,
                    refinedPath: refinedPath,
                    originalPath: originalPath
                )
            }
        } catch {
            return self.error(
                toolName: "save_meeting_refinement",
                "Failed to acquire meeting artifact lock: \(error.localizedDescription)"
            )
        }

        if let errorResult = lockedOutcome.errorResult {
            return errorResult
        }
        guard let refinedPath = lockedOutcome.refinedPath else {
            return error(
                toolName: "save_meeting_refinement",
                "Failed to persist meeting refinement to local database."
            )
        }
        let originalPath = lockedOutcome.originalPath

        NotificationCenter.default.post(name: .meetingRefinementDidSave, object: meetingID)
        DistributedNotificationCenter.default().postNotificationName(
            .meetingRefinementDidSave,
            object: meetingID.uuidString,
            userInfo: nil,
            deliverImmediately: true
        )
        // Mark the memory index stale via lightweight sidecar so headless --mcp reads
        // never silently serve pre-refinement transcripts when the GUI writer is closed.
        // Sample the invalidation timestamp AFTER SwiftData commits so any inventory pass
        // that started before commit has `passStartedAt < invalidationDate`.
        let memoryPaths = memoryPathsResolver(dataStore)
        let invalidationDate = Date()
        let invalidationError: String? = await Task.detached(priority: .utility) {
            do {
                try memoryPaths.recordExternalInvalidation(
                    sourceType: .meeting,
                    sourceID: meetingID.uuidString.lowercased(),
                    at: invalidationDate
                )
                return nil
            } catch {
                print("[Memory] Failed to write external invalidation marker for meeting \(meetingID.uuidString): \(error)")
                return error.localizedDescription
            }
        }.value

        var payload: [String: JSONValue] = [
            "id": .string(meetingID.uuidString),
            "refinedTranscriptPath": .string(refinedPath),
            "model": .string(modelLabel),
            "immutableOriginalPreserved": .bool(true),
            "memoryInvalidationRecorded": .bool(invalidationError == nil)
        ]
        if let invalidationError {
            payload["memoryInvalidationError"] = .string(invalidationError)
        }
        if let originalPath {
            payload["originalTranscriptPath"] = .string(originalPath)
        }
        if let summaryUpdate {
            payload["summaryUpdated"] = .bool(!summaryUpdate.isEmpty)
        }
        return success("save_meeting_refinement", payload)
    }

    private static func handleGetJournal(args: [String: JSONValue], engine: WorkspaceQueryEngine) async -> WorkspaceToolCallResult {
        let targetDate: Date?
        if let dateString = args["date"]?.stringValue {
            guard let parsed = WorkspaceQueryEngine.parseDate(dateString) else {
                return error(toolName: "get_journal", "Invalid date. Use YYYY-MM-DD, 'today', 'yesterday', or relative like '3d'.")
            }
            targetDate = parsed
        } else {
            targetDate = nil
        }

        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let dateString = targetDate.map { dateFormatter.string(from: $0) } ?? dateFormatter.string(from: Date())
        let journal = await engine.getJournal(date: targetDate)
        return success("get_journal", [
            "date": .string(dateString),
            "journal": journal.map(JSONValue.init(any:)) ?? .null
        ])
    }

    private static func handleListMeetings(args: [String: JSONValue], engine: WorkspaceQueryEngine) async -> WorkspaceToolCallResult {
        let params = WorkspaceQueryEngine.ListParams(
            days: args["days"]?.intValue,
            from: parseFrom(args),
            to: parseTo(args),
            limit: args["limit"]?.intValue ?? 20,
            organizer: args["organizer"]?.stringValue,
            attendee: args["attendee"]?.stringValue
        )
        let meetings = await engine.listMeetings(params)
        return success("list_meetings", ["meetings": .array(meetings.map(JSONValue.stringObject))])
    }

    private static func handleListDictations(args: [String: JSONValue], engine: WorkspaceQueryEngine) async -> WorkspaceToolCallResult {
        let params = WorkspaceQueryEngine.ListParams(
            days: args["days"]?.intValue,
            from: parseFrom(args),
            to: parseTo(args),
            limit: args["limit"]?.intValue ?? 50,
            app: args["app"]?.stringValue
        )
        let dictations = await engine.listDictations(params)
        return success("list_dictations", [
            "app": params.app.map(JSONValue.string) ?? .null,
            "dictations": .array(dictations.map(JSONValue.stringObject))
        ])
    }

    private static func handleGetDictation(args: [String: JSONValue], engine: WorkspaceQueryEngine) async -> WorkspaceToolCallResult {
        guard let idString = args["id"]?.stringValue, let id = UUID(uuidString: idString) else {
            return error(toolName: "get_dictation", "Missing or invalid dictation ID")
        }
        guard let dictation = await engine.getDictation(id: id) else {
            return error(toolName: "get_dictation", "Dictation not found: \(idString)")
        }
        return success("get_dictation", ["dictation": JSONValue(any: dictation)])
    }

    private static func handleListMemos(args: [String: JSONValue], engine: WorkspaceQueryEngine) async -> WorkspaceToolCallResult {
        let params = WorkspaceQueryEngine.ListParams(
            days: args["days"]?.intValue,
            from: parseFrom(args),
            to: parseTo(args),
            limit: args["limit"]?.intValue ?? 50
        )
        let memos = await engine.listMemos(params)
        return success("list_memos", ["memos": .array(memos.map(JSONValue.stringObject))])
    }

    private static func handleGetMemo(args: [String: JSONValue], engine: WorkspaceQueryEngine) async -> WorkspaceToolCallResult {
        guard let idString = args["id"]?.stringValue, let id = UUID(uuidString: idString) else {
            return error(toolName: "get_memo", "Missing or invalid memo ID")
        }
        guard let memo = await engine.getMemo(id: id) else {
            return error(toolName: "get_memo", "Memo not found: \(idString)")
        }
        return success("get_memo", ["memo": JSONValue(any: memo)])
    }

    private static func handleAmbientTimeline(args: [String: JSONValue], engine: WorkspaceQueryEngine) async -> WorkspaceToolCallResult {
        let params = WorkspaceQueryEngine.AmbientTimelineParams(
            days: args["days"]?.intValue,
            from: parseFrom(args),
            to: parseTo(args),
            limit: args["limit"]?.intValue ?? 100,
            app: args["app"]?.stringValue,
            urlHost: args["url_host"]?.stringValue,
            windowSubstring: args["window_substring"]?.stringValue
        )
        let snapshots = await engine.ambientTimeline(params)
        return success("ambient_timeline", ["snapshots": .array(snapshots.map(JSONValue.stringObject))])
    }

    private static func handleAmbientAppUsage(tool: String, args: [String: JSONValue], engine: WorkspaceQueryEngine) async -> WorkspaceToolCallResult {
        let params = WorkspaceQueryEngine.AmbientUsageParams(
            days: args["days"]?.intValue,
            from: parseFrom(args),
            to: parseTo(args)
        )
        let usage = await engine.ambientAppUsage(params)
        return success(tool, ["usage": .array(usage.map(JSONValue.stringObject))])
    }

    private static func handleAmbientSearch(args: [String: JSONValue], engine: WorkspaceQueryEngine) async -> WorkspaceToolCallResult {
        guard let query = args["query"]?.stringValue, !query.isEmpty else {
            return error(toolName: "ambient_search", "Missing required parameter: query")
        }

        let params = WorkspaceQueryEngine.SearchParams(
            query: query,
            type: "ambient",
            days: args["days"]?.intValue ?? 7,
            from: parseFrom(args),
            to: parseTo(args),
            limit: args["limit"]?.intValue ?? 20,
            app: args["app"]?.stringValue,
            urlHost: args["url_host"]?.stringValue,
            windowSubstring: args["window_substring"]?.stringValue
        )
        let results = await engine.serializeSearchResults(engine.ambientSearch(params))
        return success("ambient_search", [
            "query": .string(query),
            "results": .array(results.map(JSONValue.stringObject))
        ])
    }

    private static func handleListJournals(args: [String: JSONValue], engine: WorkspaceQueryEngine) async -> WorkspaceToolCallResult {
        let params = WorkspaceQueryEngine.ListParams(
            days: args["days"]?.intValue,
            from: parseFrom(args),
            to: parseTo(args),
            limit: args["limit"]?.intValue ?? 30
        )
        let journals = await engine.listJournals(params)
        return success("list_journals", ["journals": .array(journals.map(JSONValue.init(any:)))])
    }

    private static func handleGetAmbientSnapshot(args: [String: JSONValue], engine: WorkspaceQueryEngine) async -> WorkspaceToolCallResult {
        let params = WorkspaceQueryEngine.AmbientTimelineParams(days: 1, limit: 1)
        let snapshots = await engine.ambientTimeline(params)
        return success("get_ambient_snapshot", ["snapshot": snapshots.first.map(JSONValue.stringObject) ?? .null])
    }

    private static func handleGetPersonalizationMemory(
        args: [String: JSONValue],
        engine: WorkspaceQueryEngine
    ) async -> WorkspaceToolCallResult {
        if isHIPAAModeEnabled() {
            return error(
                toolName: "get_personalization_memory",
                "Personalization memory is disabled while HIPAA Mode is enabled."
            )
        }

        let appBundleId: String? = {
            let raw = args["app"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return raw.isEmpty ? nil : raw
        }()

        let surfaceKind: SurfaceKind?
        if let rawSurface = args["surface"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawSurface.isEmpty {
            guard let parsed = SurfaceKind(rawValue: rawSurface.lowercased()) else {
                let valid = SurfaceKind.allCases.map(\.rawValue).joined(separator: ", ")
                return error(
                    toolName: "get_personalization_memory",
                    "Invalid surface '\(rawSurface)'. Valid values: \(valid)."
                )
            }
            surfaceKind = parsed
        } else {
            surfaceKind = nil
        }

        let includeSuppressed = args["include_suppressed"]?.boolValue ?? false
        let limit = max(1, min(args["limit"]?.intValue ?? 50, 200))

        let memory = await engine.personalizationMemory(
            WorkspaceQueryEngine.PersonalizationMemoryParams(
                app: appBundleId,
                surface: surfaceKind,
                includeSuppressed: includeSuppressed,
                limit: limit
            )
        )

        let terms: [JSONValue] = memory.terms.map { term in
            var item: [String: JSONValue] = [
                "value": .string(term.value),
                "type": .string(term.type.rawValue),
                "aliases": .array(term.aliases.map { .string($0) }),
                "spoken_forms": .array(term.spokenForms.map { .string($0) }),
                "app_scope": optionalJSONString(term.appScope),
                "site_scope": optionalJSONString(term.siteScope),
                "surface_kind": optionalJSONString(term.surfaceKind),
                "pinned": .bool(term.isUserPinned)
            ]
            if includeSuppressed {
                item["suppressed"] = .bool(term.isSuppressed)
            }
            return .object(item)
        }

        let writingHabits: [JSONValue] = memory.writingHabits.map { habit in
            .object([
                "surface_kind": .string(habit.surfaceKind.rawValue),
                "app_scope": optionalJSONString(habit.appScope),
                "hint": .string(habit.hint)
            ])
        }

        let formattingRules: [JSONValue] = memory.formattingRules.map { rule in
            var item: [String: JSONValue] = [
                "category": .string(rule.category.rawValue),
                "preferred_value": .string(rule.preferredValue),
                "scope": .string(rule.scopeKey)
            ]
            if includeSuppressed {
                item["suppressed"] = .bool(rule.isSuppressed)
            }
            return .object(item)
        }

        return success("get_personalization_memory", [
            "terms": .array(terms),
            "writing_habits": .array(writingHabits),
            "formatting_rules": .array(formattingRules)
        ])
    }

    private static func handleMemorySearch(
        args: [String: JSONValue],
        dataStore: DataStore
    ) async -> WorkspaceToolCallResult {
        if isHIPAAModeEnabled() {
            return error(
                toolName: "memory_search",
                "Unified Memory search is disabled while HIPAA Mode is enabled."
            )
        }

        guard let query = args["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !query.isEmpty else {
            return error(toolName: "memory_search", "Missing required parameter: query")
        }

        var sourceTypes: [MemorySourceType] = []
        if let singleType = args["type"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !singleType.isEmpty {
            guard let parsed = MemorySourceType(rawValue: singleType.lowercased()) else {
                return error(toolName: "memory_search", "Invalid type '\(singleType)'. Valid values: meeting, dictation, memo.")
            }
            sourceTypes.append(parsed)
        }
        if let multiTypes = args["types"]?.arrayValue {
            for item in multiTypes {
                guard let raw = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let parsed = MemorySourceType(rawValue: raw.lowercased()) else {
                    return error(toolName: "memory_search", "Invalid entry in 'types'. Valid values: meeting, dictation, memo.")
                }
                if !sourceTypes.contains(parsed) {
                    sourceTypes.append(parsed)
                }
            }
        }

        let paths = memoryPathsResolver(dataStore)
        let clock = memoryClock
        let searchParams = MemoryQueryService.SearchParams(
            query: query,
            sourceTypes: sourceTypes.isEmpty ? nil : sourceTypes,
            app: args["app"]?.stringValue,
            speaker: args["speaker"]?.stringValue,
            from: parseFrom(args),
            to: parseTo(args),
            days: args["days"]?.intValue,
            limit: args["limit"]?.intValue ?? 20
        )

        // Execute SQLite FTS5 read & payload assembly off @MainActor so LocalAPI/MCP
        // traffic can never stall the GUI main actor during busy_timeout waits.
        return await Task.detached(priority: .userInitiated) {
            let service = MemoryQueryService(paths: paths, clock: clock)
            let response = service.search(searchParams)
            let iso = ISO8601DateFormatter()
            let results: [JSONValue] = response.hits.map { hit in
                var obj: [String: JSONValue] = [
                    "source_type": .string(hit.sourceType.rawValue),
                    "source_id": .string(hit.sourceID),
                    "title": .string(hit.title),
                    "app_name": Self.optionalJSONStringNonisolated(hit.appName),
                    "speaker_label": Self.optionalJSONStringNonisolated(hit.speakerLabel),
                    "started_at": hit.startedAt.map { .string(iso.string(from: $0)) } ?? .null,
                    "bm25_score": .double(hit.bm25Score),
                    "relevance_score": .double(hit.combinedScore),
                    "untrusted_source_text": .bool(true),
                    "quote": .string(hit.quote),
                    "citation": Self.memoryCitationJSONNonisolated(hit.citation)
                ]
                if let ts = hit.citation.timestampSec {
                    obj["timestamp_sec"] = .double(ts)
                }
                return .object(obj)
            }

            var payload: [String: JSONValue] = [
                "status": .string(response.status.rawValue),
                "workspace_generation": .int(Int(response.workspaceGeneration)),
                "query": .string(response.query),
                "count": .int(results.count),
                "results": .array(results)
            ]
            if let message = response.message {
                payload["message"] = .string(message)
            }
            return WorkspaceToolCallResult(toolName: "memory_search", payload: .object(payload), isError: false)
        }.value
    }

    private static func handleListCommitments(
        args: [String: JSONValue],
        dataStore: DataStore
    ) async -> WorkspaceToolCallResult {
        if isHIPAAModeEnabled() {
            return error(
                toolName: "list_commitments",
                "Unified Memory commitments are disabled while HIPAA Mode is enabled."
            )
        }

        let status = args["status"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "all"
        let validStatuses: Set<String> = ["open", "drifting", "completed", "all"]
        guard validStatuses.contains(status) else {
            return error(toolName: "list_commitments", "Invalid status '\(status)'. Valid values: open, drifting, completed, all.")
        }

        let owner = args["owner"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "all"
        let validOwners: Set<String> = ["me", "others", "all"]
        guard validOwners.contains(owner) else {
            return error(toolName: "list_commitments", "Invalid owner '\(owner)'. Valid values: me, others, all.")
        }

        let paths = memoryPathsResolver(dataStore)
        let clock = memoryClock
        let params = MemoryQueryService.CommitmentsParams(
            status: status,
            owner: owner,
            person: args["person"]?.stringValue,
            days: args["days"]?.intValue,
            limit: args["limit"]?.intValue ?? 50
        )

        return await Task.detached(priority: .userInitiated) {
            let service = MemoryQueryService(paths: paths, clock: clock)
            let response = service.listCommitments(params)
            let iso = ISO8601DateFormatter()
            let items: [JSONValue] = response.commitments.map { item in
                .object([
                    "stable_item_id": .string(item.stableItemID),
                    "text": .string(item.text),
                    "status": .string(item.status.rawValue),
                    "owner_role": .string(item.ownerRole),
                    "owner_raw_key": Self.optionalJSONStringNonisolated(item.ownerRawKey),
                    "owner_display_name": Self.optionalJSONStringNonisolated(item.ownerDisplayName),
                    "due_text": Self.optionalJSONStringNonisolated(item.dueText),
                    "due_at": item.dueAt.map { .string(iso.string(from: $0)) } ?? .null,
                    "observed_at": .string(iso.string(from: item.observedAt)),
                    "age_days": .int(item.ageDays),
                    "source_title": .string(item.sourceTitle),
                    "untrusted_source_text": .bool(true),
                    "quote": .string(item.quote),
                    "citation": Self.memoryCitationJSONNonisolated(item.citation)
                ])
            }

            var payload: [String: JSONValue] = [
                "status": .string(response.status.rawValue),
                "workspace_generation": .int(Int(response.workspaceGeneration)),
                "count": .int(items.count),
                "commitments": .array(items)
            ]
            if let message = response.message {
                payload["message"] = .string(message)
            }
            return WorkspaceToolCallResult(toolName: "list_commitments", payload: .object(payload), isError: false)
        }.value
    }

    private static func handleMemoryStatus(dataStore: DataStore) async -> WorkspaceToolCallResult {
        let paths = memoryPathsResolver(dataStore)
        let clock = memoryClock

        return await Task.detached(priority: .userInitiated) {
            let service = MemoryQueryService(paths: paths, clock: clock)
            let snapshot = service.status()
            let iso = ISO8601DateFormatter()

            var payload: [String: JSONValue] = [
                "state": .string(snapshot.state.rawValue),
                "workspace_generation": .int(Int(snapshot.workspaceGeneration)),
                "schema_version": .int(snapshot.schemaVersion),
                "extractor_version": .int(snapshot.extractorVersion),
                "counts_by_source_type": .object([
                    "meeting": .int(snapshot.countsBySourceType.meeting),
                    "dictation": .int(snapshot.countsBySourceType.dictation),
                    "memo": .int(snapshot.countsBySourceType.memo),
                    "total": .int(snapshot.countsBySourceType.total)
                ]),
                "chunk_count": .int(snapshot.chunkCount),
                "mention_count": .int(snapshot.mentionCount),
                "claim_counts": .object([
                    "total": .int(snapshot.claimCounts.total),
                    "open": .int(snapshot.claimCounts.open),
                    "drifting": .int(snapshot.claimCounts.drifting),
                    "completed": .int(snapshot.claimCounts.completed)
                ]),
                "last_reconciled_at": snapshot.lastReconciledAt.map { .string(iso.string(from: $0)) } ?? .null,
                "coverage_mode": .string(snapshot.coverageMode),
                "dismissed_commitment_count": .int(snapshot.dismissedCommitmentCount)
            ]
            if let message = snapshot.message {
                payload["message"] = .string(message)
            }
            return WorkspaceToolCallResult(toolName: "memory_status", payload: .object(payload), isError: false)
        }.value
    }

    private static func handleGetPersonBrief(
        args: [String: JSONValue],
        dataStore: DataStore
    ) async -> WorkspaceToolCallResult {
        if isHIPAAModeEnabled() {
            return error(
                toolName: "get_person_brief",
                "Unified Memory person briefs are disabled while HIPAA Mode is enabled."
            )
        }

        let query = args["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let entityID = args["entity_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty || (entityID != nil && !entityID!.isEmpty) else {
            return error(toolName: "get_person_brief", "Missing required parameter: query or entity_id")
        }

        let paths = memoryPathsResolver(dataStore)
        let clock = memoryClock
        let citationResolver = memoryCitationResolverFactory(dataStore)
        let params = MemoryQueryService.PersonBriefParams(
            query: query,
            entityID: (entityID?.isEmpty == false) ? entityID : nil,
            maxTokens: args["max_tokens"]?.intValue,
            limit: args["limit"]?.intValue ?? 20,
            days: args["days"]?.intValue,
            from: parseFrom(args),
            to: parseTo(args)
        )

        return await Task.detached(priority: .userInitiated) {
            let service = MemoryQueryService(paths: paths, clock: clock)
            let response = await service.getPersonBrief(params, citationResolver: citationResolver)
            let payload = MemoryContextPacketSerializer.jsonValue(for: response)
            return WorkspaceToolCallResult(toolName: "get_person_brief", payload: payload, isError: false)
        }.value
    }

    private static func handleGetTopicContext(
        args: [String: JSONValue],
        dataStore: DataStore
    ) async -> WorkspaceToolCallResult {
        if isHIPAAModeEnabled() {
            return error(
                toolName: "get_topic_context",
                "Unified Memory topic context is disabled while HIPAA Mode is enabled."
            )
        }

        guard let query = args["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !query.isEmpty else {
            return error(toolName: "get_topic_context", "Missing required parameter: query")
        }

        let paths = memoryPathsResolver(dataStore)
        let clock = memoryClock
        let citationResolver = memoryCitationResolverFactory(dataStore)
        let params = MemoryQueryService.TopicContextParams(
            query: query,
            maxTokens: args["max_tokens"]?.intValue,
            limit: args["limit"]?.intValue ?? 20,
            days: args["days"]?.intValue,
            from: parseFrom(args),
            to: parseTo(args)
        )

        return await Task.detached(priority: .userInitiated) {
            let service = MemoryQueryService(paths: paths, clock: clock)
            let response = await service.getTopicContext(params, citationResolver: citationResolver)
            let payload = MemoryContextPacketSerializer.jsonValue(for: response)
            return WorkspaceToolCallResult(toolName: "get_topic_context", payload: payload, isError: false)
        }.value
    }

    nonisolated private static func optionalJSONStringNonisolated(_ value: String?) -> JSONValue {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return .null
        }
        return .string(trimmed)
    }

    nonisolated private static func memoryCitationJSONNonisolated(_ citation: MemoryCitation) -> JSONValue {
        .object([
            "source_type": .string(citation.sourceType.rawValue),
            "source_id": .string(citation.sourceID),
            "field_variant": .string(citation.fieldVariant),
            "revision_hash": .string(citation.revisionHash),
            "byte_start": .int(citation.byteStart),
            "byte_end": .int(citation.byteEnd),
            "speaker_key": optionalJSONStringNonisolated(citation.speakerKey),
            "timestamp_sec": citation.timestampSec.map(JSONValue.double) ?? .null
        ])
    }

    private static func optionalJSONString(_ value: String?) -> JSONValue {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return .null
        }
        return .string(trimmed)
    }

    private static func handleDispatchCapabilities(args: [String: JSONValue]) -> WorkspaceToolCallResult {
        let app = args["app"]?.stringValue.flatMap(DispatchAppSurfaceKind.init(rawValue:))
        return WorkspaceToolCallResult(
            toolName: "dispatch_capabilities",
            payload: DispatchAppCapabilityCatalog.matrixPayload(app: app),
            isError: false
        )
    }

    private static func parseFrom(_ args: [String: JSONValue]) -> Date? {
        args["from"]?.stringValue.flatMap(WorkspaceQueryEngine.parseDate)
    }

    private static func parseTo(_ args: [String: JSONValue]) -> Date? {
        args["to"]?.stringValue.flatMap(WorkspaceQueryEngine.parseDate)
    }

    private static func success(_ toolName: String, _ payload: [String: JSONValue]) -> WorkspaceToolCallResult {
        WorkspaceToolCallResult(toolName: toolName, payload: .object(payload), isError: false)
    }

    private static func error(toolName: String, _ message: String) -> WorkspaceToolCallResult {
        WorkspaceToolCallResult(
            toolName: toolName,
            payload: .object(["message": .string(message)]),
            isError: true
        )
    }

    nonisolated private static func idSchema(description: String) -> JSONValue {
        .object([
            "type": .string("object"),
            "properties": .object([
                "id": .object([
                    "type": .string("string"),
                    "description": .string(description)
                ])
            ]),
            "required": .array([.string("id")])
        ])
    }

    nonisolated private static func listSchema(
        extra: [String: JSONValue],
        defaultDays: Int,
        defaultLimit: Int,
        limitDescription: String
    ) -> JSONValue {
        var properties: [String: JSONValue] = [
            "days": .object([
                "type": .string("integer"),
                "description": .string("Look back N days. Defaults to \(defaultDays). Ignored if 'from' is set.")
            ]),
            "from": .object(fromProp),
            "to": .object(toProp),
            "limit": .object([
                "type": .string("integer"),
                "description": .string(limitDescription)
            ])
        ]
        for (key, value) in extra {
            properties[key] = value
        }
        _ = defaultLimit
        return .object([
            "type": .string("object"),
            "properties": .object(properties)
        ])
    }

    nonisolated private static func ambientListSchema(defaultDays: Int, defaultLimit: Int) -> JSONValue {
        .object([
            "type": .string("object"),
            "properties": .object([
                "days": .object([
                    "type": .string("integer"),
                    "description": .string("Look back N days. Defaults to \(defaultDays). Ignored if 'from' is set.")
                ]),
                "from": .object(fromProp),
                "to": .object(toProp),
                "app": .object([
                    "type": .string("string"),
                    "description": .string("Filter by app name (e.g. 'Chrome', 'VS Code').")
                ]),
                "url_host": .object([
                    "type": .string("string"),
                    "description": .string("Filter to snapshots whose browser URL host contains this substring (e.g. 'github.com').")
                ]),
                "window_substring": .object([
                    "type": .string("string"),
                    "description": .string("Filter to snapshots whose window title contains this substring (case-insensitive).")
                ]),
                "limit": .object([
                    "type": .string("integer"),
                    "description": .string("Maximum snapshots to return. Defaults to \(defaultLimit).")
                ])
            ])
        ])
    }
}

struct WorkspaceTool: Sendable {
    let name: String
    let description: String
    let inputSchema: JSONValue
}

struct WorkspaceToolCallResult: Sendable {
    let toolName: String
    let payload: JSONValue
    let isError: Bool

    var errorMessage: String? {
        payload.objectValue?["message"]?.stringValue
    }
}

private extension JSONValue {
    static func stringObject(_ dictionary: [String: String]) -> JSONValue {
        .object(dictionary.mapValues { .string($0) })
    }

    init(any value: Any) {
        switch value {
        case let string as String:
            self = .string(string)
        case let int as Int:
            self = .int(int)
        case let double as Double:
            self = .double(double)
        case let bool as Bool:
            self = .bool(bool)
        case let strings as [String]:
            self = .array(strings.map { .string($0) })
        case let array as [Any]:
            self = .array(array.map(JSONValue.init(any:)))
        case let dictionary as [String: Any]:
            self = .object(dictionary.mapValues(JSONValue.init(any:)))
        case Optional<Any>.none:
            self = .null
        default:
            self = .string(String(describing: value))
        }
    }
}
