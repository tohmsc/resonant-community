// Bridge between the React UI and the Swift app.
//
// Requests go through a WKScriptMessageHandlerWithReply named "resonant", so
// `postMessage` returns a Promise that Swift resolves with a JSON string.
// Swift pushes events by calling `window.__resonantPush(name, payload)`.
// Outside the app, the Vite dev server and the canvas load a mock bridge
// (mockBridge.ts) on demand; production builds never include it.
//
// BRIDGE_METHODS and PUSH_EVENTS list every request and push name. The
// compiler checks them against `Methods` and `PushEvent`, and
// src/__tests__/contract.test.ts checks them against the Swift side
// (`WebUIBridge.RPCMethod` and its `push("…")` calls).

export type FeedKind = "dictation" | "meeting" | "memo";

export interface AuthResult { status: "signedIn" | "verifyEmail" | "codeSent" | "sent" | "cancelled" }

export interface AskCitation { seconds: number; speaker: string; excerpt: string }

export interface AskAnswer {
  question: string;
  answer: string;
  citations: AskCitation[];
  /** Which engine wrote the answer ("Apple Intelligence (On-device)", "Ollama · llama3.2", "On-device"…). */
  engine?: string | null;
}

// AI & Processing (WebUIBridge+AI.swift). Swift leaves nil optionals out of
// the JSON, so every optional here may be missing or null. Raw keys never
// cross the bridge: only `hasKey` and a masked `keyHint`.

export type AIProcessingMode = "auto" | "apple" | "local_ai" | "byok" | "cli" | "offline";
export type AIBYOKProvider = "anthropic" | "openai" | "openrouter" | "custom";
export type LocalAIPreset = "ollama" | "lm_studio" | "custom";
export type AISubscriptionCLI = "auto" | "claude" | "codex";

/** What a task actually runs on right now (`AIEngineResolver.resolve`). */
export interface AIEngineResolution {
  engineId: "apple" | "local_ai" | "byok" | "cli" | "offline" | (string & {});
  label: string;
  detail: string;
}

export interface DetectedCLI { id: "claude" | "codex" | (string & {}); name: string; path: string }

export interface AIStatus {
  mode: AIProcessingMode;
  dictationCleanupEnabled: boolean;
  useCLIInAuto: boolean;
  resolvedDictation: AIEngineResolution;
  resolvedMeetings: AIEngineResolution;
  appleIntelligence: { available: boolean; reason?: string | null };
  byok: {
    provider: AIBYOKProvider;
    model: string;
    defaultModel: string;
    baseUrl: string;
    hasKey: boolean;
    keyHint?: string | null;
  };
  localAI: {
    preset: LocalAIPreset;
    endpointUrl: string;
    model: string;
    hasKey: boolean;
    keyHint?: string | null;
    reachable: boolean;
    detectedModels: string[];
  };
  cli: { preferred: AISubscriptionCLI; detected: DetectedCLI[] };
}

/** Every field is optional; send only what changed. Empty keys are ignored (use ai.clearKey). */
export interface AIUpdate {
  mode?: AIProcessingMode;
  dictationCleanupEnabled?: boolean;
  useCLIInAuto?: boolean;
  byokProvider?: AIBYOKProvider;
  byokModel?: string;
  byokBaseUrl?: string;
  byokApiKey?: string;
  localAIPreset?: LocalAIPreset;
  localAIEndpointUrl?: string;
  localAIModel?: string;
  localAIApiKey?: string;
  preferredCLI?: AISubscriptionCLI;
}

export interface AITestResult { ok: boolean; engine: string; latencyMs: number; models: string[]; message: string }

export interface Person { name: string | null; email: string | null }

export interface Suggestion {
  /** "folder" = add to an existing folder; "newFolder" = create one named `name`. */
  kind: "folder" | "newFolder";
  folderID: string | null;
  name: string;
  reason: string;
}

export interface FolderSummary { id: string; name: string; count: number; builtIn?: boolean }
export interface PersonSummary { key: string; name: string; email: string | null; domain: string | null; count: number; lastAt: string }
/** A company you meet with, from attendees' email domains: an automatic folder of its meetings. */
export interface CompanySummary { domain: string; name: string; count: number; people: number; lastAt: string }
export interface TagSummary { name: string; count: number }

export interface FeedItem {
  id: string;
  kind: FeedKind;
  title: string;
  text: string;
  date: string; // ISO 8601
  appName: string | null;
  /** macOS bundle id of the app it went to (dictations). */
  bundleId: string | null;
  /** Page URL when it happened in a browser. */
  url: string | null;
  durationSeconds: number | null;
  wordCount: number | null;
  people?: Person[];
  folderIds?: string[];
  tags?: string[];
  suggestions?: Suggestion[];
}

export interface HomeSnapshot {
  firstName: string | null;
  wordsToday: number;
  counts: { dictation: number; meeting: number; memo: number };
  items: FeedItem[];
  folders?: FolderSummary[];
  people?: PersonSummary[];
  companies?: CompanySummary[];
  tags?: TagSummary[];
  isRecording: boolean;
  recordingStartedAt: string | null;
  activeMicName?: string | null;
  activeAudioSource?: "dictation" | "memo" | "meeting" | null;
}

export interface QuickSettings {
  showInDock: boolean;
  launchAtLogin: boolean;
  betaUpdates: boolean;
  /** Dictation shows in a pill at the bottom of the screen instead of the notch. */
  dictationAtBottom: boolean;
}

export interface MCPStatus {
  enabled: boolean;
  active: boolean;
  scriptPath: string | null;
  registeredClients: string[];
  /** Every client Resonant can register with, in display order. */
  knownClients?: string[];
  /** The known clients found on this Mac. */
  installedClients?: string[];
  /** Every client Resonant knows, most used first. */
  clients?: MCPClientInfo[];
  /** The light on the title-bar icon. */
  health?: MCPHealth;
  /** The latest connection check (daily, or from Refresh). */
  lastCheck?: MCPCheck | null;
  configJson: string;
  codexToml: string;
  claudeCliCommand: string;
}

export type MCPClientState = "ok" | "notInstalled" | "notRegistered" | "wrongPath" | "serverFailed" | "manual" | "disabled";
export type MCPHealth = "off" | "unknown" | "ok" | "warn" | "error";
export interface MCPClientInfo {
  id: string;
  name: string;
  bundleIds: string[];
  installed: boolean;
  /** Resonant writes this app's config itself; otherwise it's set up in the app. */
  auto: boolean;
  configPath?: string | null;
  manualHint?: string | null;
}
export interface MCPCheck {
  serverOK: boolean;
  toolCount: number;
  serverDetail: string;
  clients: { id?: string; name: string; state: MCPClientState; detail: string }[];
  checkedAt: string;
}

export interface FullSettings {
  showInDock: boolean;
  launchAtLogin: boolean;
  betaUpdates: boolean;
  dictationAtBottom: boolean;
  hasHardwareNotch?: boolean;
  hotkeyTrigger: string;
  hotkeyTriggerLabel: string;
  /** Keys that can trigger dictation, current one included (`id` is the `hotkeyTrigger` raw value). */
  hotkeyTriggerOptions?: { id: string; label: string }[];
  hotkeyMode: string;
  hotkeyHoldLockEnabled: boolean;
  hotkeyDoubleTapLockEnabled: boolean;
  commandShortcutEnabled: boolean;
  liveTranscriptPreviewEnabled: boolean;
  transcriptionLanguage: string;
  inputDeviceUID: string | null;
  followSystemMicrophone?: boolean;
  availableMics: { uid: string; name: string }[];
  memoLiveTranscriptPreviewEnabled: boolean;
  saveAudioEnabled: boolean;
  meetingJoinPromptEnabled: boolean;
  meetingAutoStartEnabled: boolean;
  meetingAutoStopEnabled: boolean;
  meetingUseCalendarHints: boolean;
  meetingUseSelectedMicrophone: boolean;
  meetingSaveAudio: boolean;
  meetingDefaultTemplateID: string;
  templates: { id: string; name: string }[];
  calendarAuthorized: boolean;
  isLoggedIn: boolean;
  userEmail: string | null;
  userDisplayName: string | null;
}

// Local speech models (WebUIBridge+Models.swift). Swift leaves nil optionals
// out of the JSON, so every optional here may be missing or null.

export interface DictationModel {
  id: string;
  displayName: string;
  description: string;
  sizeBytes: number;
  /** "~500 MB", "~1.3 GB", or "Built-in". */
  sizeLabel: string;
  isActive: boolean;
  isDownloaded: boolean;
  isLoaded: boolean;
  isDownloading: boolean;
  /** 0…1; 1 once downloaded. */
  downloadProgress: number;
  statusText?: string | null;
  error?: string | null;
  modelUrl?: string | null;
  supportedLanguageCount: number;
  supportsAutoLanguage: boolean;
}

export interface MeetingModel {
  id: string;
  displayName: string;
  description: string;
  sizeLabel: string;
  isActive: boolean;
  isDefault: boolean;
  isDownloaded: boolean;
  isDownloading: boolean;
  downloadProgress: number;
  /** Shares weights (and memory) with the dictation model. */
  sharesMemory: boolean;
  /** Set when this Mac can't run it (e.g. needs a newer macOS). */
  unavailableReason?: string | null;
  note?: string | null;
  error?: string | null;
}

export interface SpeakerModel {
  id: "room" | "recording" | (string & {});
  displayName: string;
  description: string;
  sizeLabel: string;
  isDownloaded: boolean;
  isDownloading: boolean;
  downloadProgress: number;
  error?: string | null;
}

export interface ModelsSnapshot {
  activeDictationModelId?: string | null;
  /** A dictation model is downloading or loading; switching waits for it. */
  isDictationBusy: boolean;
  dictation: DictationModel[];
  activeMeetingBackendId: string;
  isMeetingRecording: boolean;
  isMeetingDownloading: boolean;
  meeting: MeetingModel[];
  speakers: SpeakerModel[];
}

export interface DictionaryEntry {
  id: string;
  spoken: string;
  written: string;
  autoLearned: boolean;
}

export interface VaultInfo {
  workspacePath: string;
  dictationCount: number;
  meetingCount: number;
  memoCount: number;
  historyRetentionDays: number;
  mcpEnabled: boolean;
  mcpActive: boolean;
}

export interface MeetingEvent {
  id: string;
  title: string;
  start: string;
  end: string;
  url: string | null;
  attendees: number;
}

export type LivePhase = "detecting" | "starting" | "recording" | "processing" | "saved" | "error";

export interface LiveMeeting {
  phase: LivePhase;
  title: string | null;
  appName: string | null;
  startedAt: string | null;
  status?: string | null;
  audioHealth?: string | null;
  error?: string | null;
  micName?: string | null;
  notes?: string | null;
  processing?: { title: string; state: "pending" | "active" | "complete" }[] | null;
  paused?: boolean;
  /** Recorded seconds so far, pauses excluded (as of the snapshot). */
  activeSeconds?: number | null;
  /** now − activeSeconds: run the clock from here so earlier pauses don't count. */
  clockStartedAt?: string | null;
  /** The calendar occurrence being recorded (same as MeetingEvent.id). */
  eventId?: string | null;
  /** A detected meeting can start mic-only (Room Mode). */
  canStartRoomMode?: boolean;
  mics?: { uid: string; name: string }[] | null;
  /** The chosen meeting mic, or null for the system default. */
  micUid?: string | null;
  /** The physical mic UID currently active (resolved from system default when micUid is null). */
  activeMicUid?: string | null;
  /** Join URL for a detected meeting when available. */
  detectUrl?: string | null;
  /** The meeting closed: recording stops at this time unless you go back in or keep recording. */
  autoStopAt?: string | null;
}

export interface MeetingDetail {
  id: string;
  title: string;
  startedAt: string;
  endedAt: string | null;
  scheduledStart: string | null;
  scheduledEnd: string | null;
  durationSeconds: number;
  wordCount: number;
  /** The app it was recorded from (Zoom, Google Meet, …). */
  appName: string | null;
  conferencingURL: string | null;
  organizer: string | null;
  people: Person[];
  calendarName: string | null;
  /** Where the calendar event says it was: a room or an address. */
  location?: string | null;
  /** The calendar account (Google, iCloud, Exchange). */
  calendarAccount?: string | null;
  isRecurring?: boolean;
  canOpenInCalendar?: boolean;
  canOpenInGoogle?: boolean;
  summary: string | null;
  enhancedNotes: string | null;
  userNotes: string | null;
  postMeetingNotes: string | null;
  actionItems: { text: string; owner: string | null; due: string | null; done: boolean; seconds: number | null }[];
  bookmarks: { label: string; seconds: number }[];
  /** Markdown: "**Speaker** (m:ss)" then the words, per turn. */
  transcript: string | null;
  hasRefinedTranscript: boolean;
  hasAudio: boolean;
  folderId: string | null;
}

export interface CalendarState {
  status: "authorized" | "notDetermined" | "denied";
  accounts: { title: string; kind: "google" | "icloud" | "exchange" | "local" | "other"; calendars: number }[];
  eventsToday: number;
}

export interface ImportSource {
  id: "wisprFlow" | "fireflies" | "granola" | "zoomLocal" | "aquaVoice";
  name: string;
  kind: "dictations" | "meetings";
  available: boolean;
  detail: string;
  needsKey: boolean;
  bundleId: string | null;
}

export interface MeetingsToday {
  calendarAccess: boolean;
  events: MeetingEvent[];
  live: LiveMeeting | null;
}

/** Screens that still live in the SwiftUI window. */
export type LegacyTab = "settings" | "dictionary" | "insights" | "meetings" | "vault" | "space" | "account" | "support";

interface Methods {
  "home.snapshot": { params: undefined; result: HomeSnapshot };
  "settings.get": { params: undefined; result: QuickSettings };
  "settings.set": { params: { key: keyof QuickSettings; value: boolean }; result: QuickSettings };
  "settings.full": { params: undefined; result: FullSettings };
  "settings.update": { params: { patch: Partial<Record<string, boolean | string | null>> }; result: FullSettings };
  "item.copy": { params: { id: string }; result: { ok: boolean } };
  "item.delete": { params: { id: string }; result: { ok: boolean } };
  "clipboard.write": { params: { text: string }; result: { ok: boolean } };
  "app.openLegacy": { params: { tab: LegacyTab }; result: { ok: boolean } };
  "app.exportDiagnostics": { params: undefined; result: { ok: boolean } };
  "app.ready": { params: undefined; result: { ok: boolean } };
  "meetings.today": { params: undefined; result: MeetingsToday };
  "meetings.record": { params: { eventId?: string }; result: MeetingsToday };
  "meetings.joinAndRecord": { params: { eventId?: string }; result: MeetingsToday };
  "meetings.stop": { params: undefined; result: MeetingsToday };
  /** "Not now" on a detected meeting: hides it and stops re-prompting for it. */
  "meetings.dismiss": { params: undefined; result: MeetingsToday };
  "meetings.join": { params: { eventId: string }; result: { ok: boolean } };
  /** Start a detected meeting with the microphone only (in-person / Room Mode). */
  "meetings.startRoom": { params: undefined; result: MeetingsToday };
  "meetings.pause": { params: undefined; result: MeetingsToday };
  /** "Keep recording" after the meeting closed: cancels the pending auto-stop. */
  "meetings.keepRecording": { params: undefined; result: MeetingsToday };
  "meetings.bookmark": { params: undefined; result: { ok: boolean } };
  /** uid null = follow the system default input. */
  "meetings.selectMic": { params: { uid: string | null }; result: MeetingsToday };
  "meetings.audioSettings": { params: undefined; result: { ok: boolean } };
  "calendar.state": { params: undefined; result: CalendarState };
  /** Asks for calendar access, or opens Privacy & Security after a "Don't Allow". */
  "calendar.connect": { params: undefined; result: CalendarState };
  /** System Settings › Internet Accounts (add Google there). */
  "calendar.openAccounts": { params: undefined; result: { ok: boolean } };
  "meetings.detail": { params: { id: string }; result: MeetingDetail };
  "meetings.openInCalendar": { params: { id: string; target: "calendar" | "google" }; result: { ok: boolean } };
  "meetings.revealFile": { params: { id: string }; result: { ok: boolean } };
  "meetings.openAudio": { params: { id: string }; result: { ok: boolean } };
  "meetings.recipes": { params: undefined; result: { id: string; title: string }[] };
  /** With `meetingId`, asks a saved meeting; without, the one recording now. */
  "meetings.ask": { params: { question?: string; recipe?: string; meetingId?: string }; result: AskAnswer };
  "meetings.notes": { params: { text: string; session?: string | null }; result: { ok: boolean } };
  "mcp.status": { params: undefined; result: MCPStatus };
  "mcp.setEnabled": { params: { enabled: boolean }; result: MCPStatus };
  "mcp.refresh": { params: undefined; result: MCPStatus };
  "mcp.check": { params: undefined; result: MCPCheck };
  "mcp.register": { params: { id: string }; result: MCPCheck };
  "dictionary.list": { params: undefined; result: DictionaryEntry[] };
  "dictionary.add": { params: { spoken?: string; written: string }; result: DictionaryEntry[] };
  "dictionary.delete": { params: { id: string }; result: DictionaryEntry[] };
  "vault.info": { params: undefined; result: VaultInfo };
  "vault.reveal": { params: undefined; result: { ok: boolean } };
  "import.sources": { params: undefined; result: ImportSource[] };
  "import.run": { params: { source: ImportSource["id"]; apiKey?: string }; result: { imported: number; skipped: number } };
  "companion.mode": { params: { mode: CompanionMode | "close" }; result: { ok: boolean } };
  "org.createFolder": { params: { name: string; itemId?: string }; result: { ok: boolean; folderId?: string } };
  "org.renameFolder": { params: { folderId: string; name: string }; result: { ok: boolean } };
  "org.deleteFolder": { params: { folderId: string }; result: { ok: boolean } };
  "org.addToFolder": { params: { itemId: string; folderId: string }; result: { ok: boolean } };
  "org.removeFromFolder": { params: { itemId: string; folderId: string }; result: { ok: boolean } };
  "org.setTags": { params: { itemId: string; tags: string[] }; result: { ok: boolean } };
  "org.autoTag": { params: { itemId: string }; result: { ok: boolean; tags: string[] } };
  "auth.providers": { params: undefined; result: { id: string; title: string }[] };
  "auth.state": { params: undefined; result: { signedIn: boolean } };
  "auth.oauth": { params: { provider: string }; result: AuthResult };
  "auth.password": { params: { email: string; password: string }; result: AuthResult };
  "auth.sendCode": { params: { email: string }; result: AuthResult };
  "auth.verifyCode": { params: { email: string; code: string }; result: AuthResult };
  "auth.verifyEmail": { params: { email: string; code: string }; result: AuthResult };
  "auth.resendVerification": { params: { email: string }; result: AuthResult };
  "auth.cancel": { params: undefined; result: { ok: boolean } };
  "auth.openAccount": { params: undefined; result: { ok: boolean } };
  "auth.close": { params: undefined; result: { ok: boolean } };
  "window.drag": { params: undefined; result: { ok: boolean } };
  "window.zoom": { params: undefined; result: { ok: boolean } };
  /** PNG data URLs of installed apps' icons, keyed by bundle id; missing = not installed. */
  /** PNG data URLs of company website icons, keyed by email domain; personal mail domains and misses are left out. */
  "icons.domains": { params: { domains: string[] }; result: Record<string, string> };
  "icons.native": { params: { bundleIds: string[] }; result: Record<string, string> };
  "backup.exportLocal": { params: undefined; result: LocalBackupExportResult };
  "backup.importLocal": { params: undefined; result: LocalBackupImportResult };
  "models.list": { params: undefined; result: ModelsSnapshot };
  "models.selectDictation": { params: { id: string }; result: ModelsSnapshot };
  /** Selects the model too, then downloads and loads it; progress arrives as models.changed. */
  "models.downloadDictation": { params: { id: string }; result: ModelsSnapshot };
  "models.deleteDictation": { params: { id: string }; result: ModelsSnapshot };
  "models.selectMeeting": { params: { id: string }; result: ModelsSnapshot };
  "models.downloadMeeting": { params: { id: string }; result: ModelsSnapshot };
  "models.downloadSpeaker": { params: { id: string }; result: ModelsSnapshot };
  "ai.status": { params: undefined; result: AIStatus };
  "ai.update": { params: AIUpdate; result: AIStatus };
  "ai.clearKey": { params: { target: "byok" | "local_ai" }; result: AIStatus };
  "ai.test": { params: undefined; result: AITestResult };
  "support.submit": { params: { kind: "support" | "bug" | "feature" | "team"; severity?: string; message: string; email?: string }; result: { ok: boolean; ticketId: string; state: string; t3Dispatched: boolean } };
}

export interface LocalBackupExportResult {
  ok: boolean;
  cancelled: boolean;
  path: string | null;
  entryCount: number;
  byteSize: number;
  message: string | null;
}

export interface LocalBackupImportResult {
  ok: boolean;
  cancelled: boolean;
  path: string | null;
  entryCount: number;
  message: string | null;
}

export interface ImportProgress { source: ImportSource["id"]; phase: "reading" | "listing" | "fetching" | "transcribing" | "saving"; done: number; total: number | null }

export type PushEvent =
  | { name: "feed.changed"; payload: null }
  | { name: "import.progress"; payload: ImportProgress }
  | { name: "recording.changed"; payload: { isRecording: boolean; startedAt: string | null; source?: "dictation" | "memo" | "meeting" | null; micName?: string | null } }
  | { name: "mic.level"; payload: { level: number; active?: boolean; source?: "dictation" | "memo" | "meeting" | null; micName?: string | null } }
  | { name: "meeting.changed"; payload: null }
  | { name: "companion.mode"; payload: { mode: CompanionMode } }
  | { name: "meeting.level"; payload: { me: number; them: number } }
  | { name: "mcp.changed"; payload: MCPStatus | null }
  | { name: "models.changed"; payload: ModelsSnapshot };

export type CompanionMode = "dock" | "dock-open" | "detect" | "panel";

export type BridgeMethod = keyof Methods;
export type PushEventName = PushEvent["name"];

/** Every request method Swift answers (`WebUIBridge.RPCMethod`). */
export const BRIDGE_METHODS = [
  "home.snapshot",
  "settings.get",
  "settings.set",
  "settings.full",
  "settings.update",
  "item.copy",
  "item.delete",
  "clipboard.write",
  "app.openLegacy",
  "app.exportDiagnostics",
  "app.ready",
  "meetings.today",
  "meetings.record",
  "meetings.joinAndRecord",
  "meetings.stop",
  "meetings.dismiss",
  "meetings.join",
  "meetings.startRoom",
  "meetings.pause",
  "meetings.keepRecording",
  "meetings.bookmark",
  "meetings.selectMic",
  "meetings.audioSettings",
  "calendar.state",
  "calendar.connect",
  "calendar.openAccounts",
  "meetings.detail",
  "meetings.openInCalendar",
  "meetings.revealFile",
  "meetings.openAudio",
  "meetings.recipes",
  "meetings.ask",
  "meetings.notes",
  "mcp.status",
  "mcp.setEnabled",
  "mcp.refresh",
  "mcp.check",
  "mcp.register",
  "dictionary.list",
  "dictionary.add",
  "dictionary.delete",
  "vault.info",
  "vault.reveal",
  "import.sources",
  "import.run",
  "companion.mode",
  "org.createFolder",
  "org.renameFolder",
  "org.deleteFolder",
  "org.addToFolder",
  "org.removeFromFolder",
  "org.setTags",
  "org.autoTag",
  "auth.providers",
  "auth.state",
  "auth.oauth",
  "auth.password",
  "auth.sendCode",
  "auth.verifyCode",
  "auth.verifyEmail",
  "auth.resendVerification",
  "auth.cancel",
  "auth.openAccount",
  "auth.close",
  "window.drag",
  "window.zoom",
  "icons.domains",
  "icons.native",
  "backup.exportLocal",
  "backup.importLocal",
  "support.submit",
  "models.list",
  "models.selectDictation",
  "models.downloadDictation",
  "models.deleteDictation",
  "models.selectMeeting",
  "models.downloadMeeting",
  "models.downloadSpeaker",
  "ai.status",
  "ai.update",
  "ai.clearKey",
  "ai.test",
] as const satisfies readonly BridgeMethod[];

/** Every event Swift pushes through `window.__resonantPush`. */
export const PUSH_EVENTS = [
  "feed.changed",
  "import.progress",
  "recording.changed",
  "mic.level",
  "meeting.changed",
  "companion.mode",
  "meeting.level",
  "mcp.changed",
  "models.changed",
] as const satisfies readonly PushEventName[];

// Compile-time checks: each list names every member of its union (the
// `satisfies` clauses above already reject names outside it).
type IsExactly<A, B> = [A] extends [B] ? ([B] extends [A] ? true : false) : false;
type Assert<T extends true> = T;
export type BridgeMethodsAreExhaustive = Assert<IsExactly<(typeof BRIDGE_METHODS)[number], BridgeMethod>>;
export type PushEventsAreExhaustive = Assert<IsExactly<(typeof PUSH_EVENTS)[number], PushEventName>>;

type Handler = { postMessage(body: unknown): Promise<unknown> };

declare global {
  interface Window {
    webkit?: { messageHandlers?: { resonant?: Handler } };
    __resonantPush?: (name: string, payload: unknown) => void;
  }
}

const listeners = new Set<(e: PushEvent) => void>();
window.__resonantPush = (name, payload) => {
  listeners.forEach((fn) => fn({ name, payload } as PushEvent));
};

export function onPush(fn: (e: PushEvent) => void): () => void {
  listeners.add(fn);
  return () => listeners.delete(fn);
}

export const isNative = Boolean(window.webkit?.messageHandlers?.resonant);

export async function call<M extends keyof Methods>(
  method: M,
  ...params: Methods[M]["params"] extends undefined ? [] : [Methods[M]["params"]]
): Promise<Methods[M]["result"]> {
  const handler = window.webkit?.messageHandlers?.resonant;
  if (!handler) {
    // Dead code in production builds, so the mocks are never bundled.
    if (import.meta.env.DEV) {
      const { mock } = await import("./mockBridge");
      return mock(method, params[0]) as Promise<Methods[M]["result"]>;
    }
    throw new Error("Resonant native bridge unavailable");
  }
  const raw = await handler.postMessage({ method, params: params[0] ?? null });
  return (typeof raw === "string" ? JSON.parse(raw) : raw) as Methods[M]["result"];
}
