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

export type FeedKind = "dictation" | "command" | "meeting" | "memo";

export type AudioSource = "dictation" | "command" | "memo" | "meeting";

export interface AICommandFolderBinding {
  id: string;
  folderPath: string;
  botId: string;
}

export interface ClientLaunchResult {
  opened: boolean;
  clientId: string;
  clientName: string;
  method: string;
  copiedToClipboard: boolean;
  message?: string | null;
  replyText?: string | null;
  steps?: string[] | null;
  itemId?: string | null;
}

export type CommandReplyMode = "adaptive" | "pill" | "openApp";
export type CommandTargetKind = "local" | "webhook";
export type CommandWebhookPreset = "grokbot" | "openclaw" | "agent-thread" | "custom";
export type CommandWebhookAuthMode = "none" | "bearer" | "header" | "hmac";
export type CommandWebhookPayloadFormat = "text" | "message" | "prompt" | "content" | "envelope";

export interface CommandPairingStartResult {
  sessionId: string;
  nonce: string;
  preset: CommandWebhookPreset;
  callbackUrl: string;
  deepLinkUrl: string;
  instructions: string;
  expiresAt: string;
  launchedApp: boolean;
  launchMethod: string | null;
  copiedToClipboard: boolean;
  launchMessage: string | null;
}

export interface CommandPairingPayload {
  sessionId: string;
  preset: CommandWebhookPreset;
  name: string;
  url: string;
  authMode: CommandWebhookAuthMode;
  authHeaderName?: string | null;
  signaturePrefix?: string | null;
  payloadFormat: CommandWebhookPayloadFormat;
  triggerPrefix?: string | null;
  includeContext?: boolean;
  hasSecret: boolean;
  secretHint?: string | null;
  source: "loopback-post" | "loopback-link" | "deeplink";
  host: string | null;
  verifiedSession?: boolean;
}

export interface CommandWebhookDTO {
  id: string;
  name: string;
  preset: CommandWebhookPreset;
  url: string;
  host?: string | null;
  authMode: CommandWebhookAuthMode;
  authHeaderName?: string | null;
  signaturePrefix?: string | null;
  payloadFormat: CommandWebhookPayloadFormat;
  triggerPrefix?: string | null;
  includeContext: boolean;
  extraHeaderNames: string[];
  enabled: boolean;
  hasSecret: boolean;
  secretHint?: string | null;
}

export interface SaveCommandWebhookParams {
  id?: string;
  name: string;
  preset: CommandWebhookPreset;
  url: string;
  authMode: CommandWebhookAuthMode;
  authHeaderName?: string;
  signaturePrefix?: string;
  payloadFormat: CommandWebhookPayloadFormat;
  triggerPrefix?: string;
  includeContext?: boolean;
  extraHeaders?: Record<string, string>;
  keepExtraHeaderNames?: string[];
  enabled?: boolean;
  secret?: string;
  clearSecret?: boolean;
  setAsDefault?: boolean;
  pairingSessionId?: string;
}

export interface CommandWebhookTestResult {
  ok: boolean;
  statusCode?: number | null;
  latencyMs: number;
  message: string;
  responsePreview?: string | null;
}

export interface CommandTarget {
  id: string;
  name: string;
  installed: boolean;
  supportsDeepLink: boolean;
  kind?: CommandTargetKind;
  preset?: CommandWebhookPreset | null;
  host?: string | null;
  hasSecret?: boolean;
  enabled?: boolean;
  triggerPrefix?: string | null;
}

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
export type AIBYOKProvider = "anthropic" | "openai" | "gemini" | "openrouter" | "custom";
export type LocalAIPreset = "ollama" | "lm_studio" | "custom";
export type AISubscriptionCLI = "auto" | "claude" | "codex" | "gemini";

/** What a task actually runs on right now (`AIEngineResolver.resolve`). */
export interface AIEngineResolution {
  engineId: "apple" | "local_ai" | "byok" | "cli" | "offline" | (string & {});
  label: string;
  detail: string;
  isAvailable?: boolean;
}

export interface DetectedCLI { id: "claude" | "codex" | "gemini" | (string & {}); name: string; path: string }

export interface AskRecipe {
  id: string;
  title: string;
  prompt?: string;
  isBuiltIn?: boolean;
}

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

export type SidebarSection = "folders" | "companies" | "people" | "tags";
export type SidebarSortMode = "az" | "recent" | "count" | "custom";
export type HideableSection = "companies" | "people";
export interface SidebarOrder {
  sort: Record<SidebarSection, SidebarSortMode>;
  customOrder: Record<SidebarSection, string[]>;
  /** Company domains and person keys hidden from the sidebar. */
  hidden?: Record<HideableSection, string[]>;
}

export interface FolderSummary {
  id: string;
  name: string;
  count: number;
  builtIn?: boolean;
  origin?: "user" | "template" | string;
  emoji?: string | null;
  lastAt?: string | null;
}

export interface ProjectTemplateSummary {
  id: string;
  name: string;
  hint: string;
  suggestedKeywords?: string[];
}

export type FilingRuleKind = "company" | "person" | "series" | "titleContains";

export interface FilingRuleDTO {
  id: string;
  folderId: string;
  kind: FilingRuleKind;
  value: string;
}

export interface MovedMeetingUndo {
  meetingId: string;
  previousFolderId?: string | null;
  previousFiledReason?: string | null;
  wasHandled: boolean;
}

export interface PreviousRuleSnapshot {
  index: number;
  rule: FilingRuleDTO;
}

export interface EntityRuleUndo {
  kind: FilingRuleKind;
  value: string;
  previousFolderId?: string | null;
  targetFolderId?: string | null;
  movedMeetings?: MovedMeetingUndo[];
  skippedHandledIds?: string[];
  previousRules?: PreviousRuleSnapshot[];
  expectedRevision?: number | null;
}

export interface RuleOfferDTO {
  folderId: string;
  folderName: string;
  unfiledCount: number;
}

export interface CompanyLinkSuggestionDTO {
  email: string;
  name: string;
  count: number;
  reason: string;
}

export interface PersonSummary {
  key: string;
  name: string;
  email: string | null;
  domain: string | null;
  emails?: string[];
  aliasKeys?: string[];
  companyId?: string | null;
  companyName?: string | null;
  viaLink?: boolean;
  isSelf?: boolean;
  count: number;
  lastAt: string;
  mergeSuggestion?: VoiceMergeSuggestionDTO | null;
}

export interface CompanyMemberSummary {
  key: string;
  name: string;
  email: string | null;
  domain: string | null;
  viaLink?: boolean;
  count: number;
}

/** A company you meet with, from attendees' email domains or explicit links: an automatic collection of its meetings. */
export interface CompanySummary {
  id?: string;
  domain: string;
  domains?: string[];
  name: string;
  count: number;
  people: number;
  members?: CompanyMemberSummary[];
  lastAt: string;
  ruleOffer?: RuleOfferDTO | null;
  linkSuggestion?: CompanyLinkSuggestionDTO | null;
}

export interface TagSummary { name: string; count: number; lastAt?: string | null }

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
  folderPath?: string | null;
  people?: Person[];
  companyIds?: string[];
  folderIds?: string[];
  tags?: string[];
  suggestions?: Suggestion[];
  notesPreview?: string | null;
  hasNotes?: boolean;
  hasTranscript?: boolean;
  calendarEventID?: string | null;
  canContinue?: boolean | null;
  filedReason?: string | null;
  replyText?: string | null;
  commandSteps?: string[] | null;
}

export interface HomeSnapshot {
  firstName: string | null;
  wordsToday: number;
  counts: { dictation: number; meeting: number; memo: number; command?: number };
  items: FeedItem[];
  folders?: FolderSummary[];
  templates?: ProjectTemplateSummary[];
  rules?: FilingRuleDTO[];
  people?: PersonSummary[];
  companies?: CompanySummary[];
  /** Hidden from the sidebar; listed so its right-click menu can show them again. */
  hiddenPeople?: PersonSummary[];
  hiddenCompanies?: CompanySummary[];
  tags?: TagSummary[];
  selfEmails?: string[];
  ownDomains?: string[];
  sidebarCollapsedSections?: string[];
  sidebarHiddenShortcuts?: string[];
  sidebarOrder?: SidebarOrder;
  isRecording: boolean;
  recordingStartedAt: string | null;
  activeMicName?: string | null;
  activeAudioSource?: AudioSource | null;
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
  supportsDeepLink?: boolean;
}
export interface MCPCheck {
  serverOK: boolean;
  toolCount: number;
  serverDetail: string;
  clients: { id?: string; name: string; state: MCPClientState; detail: string }[];
  checkedAt: string;
}

export type RemoteMCPMode =
  | "local"
  | "lan"
  | "cloudflare_quick"
  | "cloudflare_named"
  | "tailscale_funnel"
  | "tailscale_serve";

export type RemoteMCPTunnelState =
  | "off"
  | "starting"
  | "ready"
  | "error"
  | "blocked_hipaa";

export interface RemoteMCPOAuthClient {
  id: string;
  name: string;
  createdAt: string;
  lastUsedAt?: string | null;
}

export interface RemoteMCPStatus {
  enabled: boolean;
  running: boolean;
  port: number | null;
  localUrl: string;
  mode: RemoteMCPMode;
  tunnelState: RemoteMCPTunnelState;
  tunnelDetail: string | null;
  cleanupWarning?: string | null;
  publicUrl: string | null;
  activeUrl: string;
  secretPathEnabled: boolean;
  secretPathUrl: string | null;
  bearerToken: string;
  pairingCode: string;
  customPublicUrl: string;
  hasCloudflareTunnelToken: boolean;
  cloudflaredInstalled: boolean;
  tailscaleInstalled: boolean;
  tailscaleRunning: boolean;
  tailscaleDnsName: string | null;
  tailscaleIp?: string | null;
  lanUrl?: string | null;
  hipaaBlocked: boolean;
  oauthClients: RemoteMCPOAuthClient[];
  claudeCliCommand: string;
  codexCliCommand: string;
  httpJsonConfig: string;
}

export interface RemoteMCPConfigureParams {
  enabled: boolean;
  mode: RemoteMCPMode;
  customPublicUrl?: string;
  cloudflareTunnelToken?: string;
  clearCloudflareTunnelToken?: boolean;
  secretPathEnabled?: boolean;
}

export interface LevelColorOption {
  index: number;
  name: string;
  abbreviation: string;
  minWords: number;
  hue: number;
  hex: string;
  unlocked: boolean;
}

export interface ShortcutLegendRow {
  id: string;
  action: string;
  prefix: string | null;
  keys: string[];
}

export interface PasteDiagnosticReport {
  deliveryMode: string;
  targetApplicationName: string | null;
  targetBundleId: string | null;
  accessibilityTrusted: boolean;
  secureInputActive: boolean;
  blockingModifierFlags: number;
  deliverySucceeded: boolean;
  failureType: string | null;
}

export interface AppUpdateState {
  available: boolean;
  version: string | null;
  displayVersion: string | null;
  phase: "available" | "downloading" | "preparingToInstall" | "readyToRestart" | null;
  title: string | null;
  subtitle: string | null;
  canRelaunch: boolean;
}

export interface WebNavigationRoute {
  screen: string;
  section?: string | null;
  itemId?: string | null;
  anchor?: string | null;
  reason?: string | null;
}

export interface VoiceMergeMemberDTO {
  key: string;
  displayName: string;
  email: string | null;
  hasVoiceprint: boolean;
  speechSeconds: number;
  meetingCount: number;
  isPrimaryRecommended: boolean;
  similarityToPrimary?: number | null;
  aliasEmails?: string[];
  sampleCount?: number;
}

export interface VoiceMergePairEvidenceDTO {
  leftKey: string;
  rightKey: string;
  similarity: number | null;
  lowerQuartileSimilarity: number | null;
  zScore: number | null;
  margin: number | null;
  confidence: number;
  rule: string;
  reasons: string[];
}

export interface VoiceMergeSuggestionDTO {
  id: string;
  recommendedPrimaryKey: string;
  confidence: number;
  confidenceTier: "high" | "likely" | (string & {});
  acousticSimilarity: number | null;
  reasons: string[];
  members: VoiceMergeMemberDTO[];
  pairwise: VoiceMergePairEvidenceDTO[];
}

export interface LearnedVoiceprintDTO {
  personKey: string;
  displayName: string;
  email: string | null;
  aliasEmails: string[];
  aliasKeys: string[];
  speechSeconds: number;
  sampleCount: number;
  meetingCount: number;
  lastUpdatedAt: string;
}

export interface VoiceMergeOverviewDTO {
  suggestions: VoiceMergeSuggestionDTO[];
  voiceprints: LearnedVoiceprintDTO[];
  contactsAuthorized: boolean;
}

export interface MergePeopleResult {
  ok: boolean;
  primaryKey?: string | null;
  mergedKeys?: string[];
  consumedKeys?: string[];
  undoToken?: string | null;
}

export interface VoiceProfileStatus {
  hasVoiceProfile: boolean;
  isRecording: boolean;
  isSaving: boolean;
  level: number;
  elapsed: number;
  progress: number;
  canStopAndSave: boolean;
  minimumDuration: number;
  errorMessage: string | null;
  voiceprintCount: number;
  isVaultCorrupt: boolean;
  learningEnabled: boolean;
  saveAudioEnabled: boolean;
  speakerModelReady: boolean;
  selectedInputDeviceAvailable: boolean;
  mergeSuggestionCount?: number;
}

export interface SmartLinkDTO {
  id: string;
  trigger: string;
  url: string;
  label: string;
  isEnabled: boolean;
}

export interface PersonalizationEntityDTO {
  id: string;
  value: string;
  type: string;
  scope: string;
  confidence: number;
  positiveCount: number;
  negativeCount: number;
  isUserPinned: boolean;
  isSuppressed: boolean;
  eligibility: string;
}

export interface PersonalizationFormatPreferenceDTO {
  id: string;
  category: string;
  scope: string;
  preferredValue: string;
  confidence: number;
  positiveCount: number;
  negativeCount: number;
  isSuppressed: boolean;
  eligibility: string;
}

export interface PersonalizationStyleDTO {
  id: string;
  scope: string;
  evidenceCount: number;
  summary: string;
}

export interface PersonalizationStatus {
  disclosureLocalMemory: string;
  disclosureCloudExamples: string;
  disclosureDeviceConsent: string;
  disclosureHipaaDisabled: string;
  debugDiagnosticsAvailable: boolean;
  hipaaMode: boolean;
  cloudExamplesEnabled: boolean;
  effectiveCloudExamplesEnabled: boolean;
  eligibleTermsCount: number;
  eligibleHabitsCount: number;
  eligibleFormattingCount: number;
  correctionEventsCount: number;
  outcomeStatusText: string;
  outcomesCoverageText: string;
  outcomesNoEditText: string;
  entities: PersonalizationEntityDTO[];
  formatPreferences: PersonalizationFormatPreferenceDTO[];
  styles: PersonalizationStyleDTO[];
}

export type WritingStyleScope = "chat" | "email" | "other" | "app";
export type WritingOpeningCase = "default" | "lowercase" | "sentence_case";
export type WritingTrailingPeriod = "default" | "omit" | "always";
export type WritingAutoBullets = "default" | "off";

export interface WritingStyleRule {
  id: string;
  scope: WritingStyleScope;
  appMatch?: string | null;
  label: string;
  polishLevel?: "verbatim" | "clean" | "polished" | null;
  openingCase: WritingOpeningCase;
  trailingPeriod: WritingTrailingPeriod;
  autoBullets: WritingAutoBullets;
  instruction: string;
  enabled: boolean;
}

export type InsightsTimeRange = "Today" | "7D" | "30D" | "All";

export interface InsightsSnapshot {
  range: InsightsTimeRange | string;
  totalDictations: number;
  totalDictationWords: number;
  totalDictationSeconds: number;
  totalMemos: number;
  totalMemoWords: number;
  totalMemoSeconds: number;
  totalTalkingSeconds: number;
  totalCapturedWords: number;
  totalMeetings: number;
  totalMeetingWords: number;
  totalMeetingSeconds: number;
  averageWordsPerMinute: number;
  estimatedMinutesSaved: number;
  streakDays: number;
  longestStreakDays: number;
  currentLevelName: string;
  currentLevelNumber: number;
  levelProgress: number;
  wordsToNextLevel: number | null;
  nextLevelName: string | null;
  topApps: { id: string; appName: string; bundleId: string; dictationCount: number; wordCount: number; durationSeconds: number; shareOfSpeakingTime: number }[];
  meetingApps: { id: string; appName: string; meetingCount: number; durationSeconds: number }[];
  dailyActivity: { day: string; label: string; speakingSeconds: number; words: number; dictations: number; meetings: number }[];
}

export interface MeetingTemplateSectionDTO {
  id: string;
  title: string;
  guidance: string;
  kind: string;
}

export interface MeetingTemplateDTO {
  id: string;
  name: string;
  summary: string;
  iconName: string;
  isBuiltIn: boolean;
  sections: MeetingTemplateSectionDTO[];
}

export interface WebhookDeliveryDTO {
  id: string;
  event: string;
  webhookURL: string;
  state: string;
  attempts: number;
  lastError: string | null;
  lastStatusCode: number | null;
  createdAt: string;
  lastAttemptAt: string | null;
  nextAttemptAt: string | null;
}

export interface ExcludedAppDTO {
  bundleId: string;
  name: string;
}

export interface PrivacyExcludedApps {
  excluded: ExcludedAppDTO[];
  runningApps: ExcludedAppDTO[];
}

/** Unified Memory index status (mirrors `MemoryStatusDTO` in WebUIBridge+Privacy.swift). */
export interface MemoryStatus {
  state: "ready" | "paused" | "rebuilding" | "clearing" | "unavailable" | "stale" | (string & {});
  workspaceGeneration: number;
  schemaVersion: number;
  extractorVersion: number;
  countsBySourceType: { meeting: number; dictation: number; memo: number; total: number };
  chunkCount: number;
  mentionCount: number;
  claimCounts: { total: number; open: number; drifting: number; completed: number };
  /** ISO 8601. Swift omits the key when the index has never reconciled. */
  lastReconciledAt?: string | null;
  coverageMode: "deterministic_only" | "enriched" | "mixed" | (string & {});
  dismissedCommitmentCount: number;
  /** Omitted by Swift when there is nothing to say. */
  message?: string | null;
}

export interface OnboardingSnapshot {
  step: "welcome" | "permissions" | "practice" | "done" | (string & {});
  stepIndex: number;
  totalSteps: number;
  triggerKey: string;
  triggerKeyLabel: string;
  triggerShortName: string;
  hotkeyMode: string;
  triggerOptions: { id: string; label: string }[];
  fnFallbackReason: string | null;
  selectedMic: string;
  availableMics: { uid: string; name: string }[];
  permissions: {
    microphone: boolean;
    microphoneNotDetermined: boolean;
    accessibility: boolean;
    accessibilityPromptFired: boolean;
    inputMonitoring: boolean;
    inputMonitoringPromptFired: boolean;
    allGranted: boolean;
  };
  model: {
    id: string;
    displayName: string;
    ready: boolean;
    isDownloading: boolean;
    progress: number;
    statusText: string | null;
    error: string | null;
  };
  isRecording: boolean;
  isFinishingCapture: boolean;
  practiceOutcome: "transcribed" | "already_activated" | "skipped" | null;
  practicePreview: string | null;
  deliveredAppName: string | null;
  failedAttempts: number;
  lastFailureWasMicrophoneStart: boolean;
  skipReason: "model_error" | "attempt_failed" | "timeout" | null;
  canContinuePractice: boolean;
  showsMicrophonePicker: boolean;
  detectedAgentClients: string[];
  agentAccessEnabled: boolean;
}

export type DictationIndicatorStyle =
  | "notch"
  | "bottomPill"
  | "glassOrb"
  | "caretDot"
  | "bezelSlit"
  | "menuBarGlyph"
  | "leftMarginSliver"
  | "cornerChamfer"
  | "windowCornerPip";

/** Bottom Pill sub-option: how much the pill shows while recording. */
export type BottomPillLayout = "compact" | "classic" | "minimal" | "glass";
export type GlassOrbSize = "small" | "medium" | "large";
export type GlassOrbTint = "clear" | "blue" | "violet" | "pink" | "amber" | "mint" | "graphite";
/** Where a recording meeting shows itself: a tab on the right screen edge, or ears beside the notch. */
export type MeetingIndicatorStyle = "screenEdge" | "notch";

export interface DisplayOption {
  id: number;
  name: string;
  isPrimary?: boolean;
}

export type ScreenSceneKind =
  | "slide"
  | "code"
  | "document"
  | "spreadsheet"
  | "diagram"
  | "dashboard"
  | "browser"
  | "terminal"
  | "screen";

export type ScreenCaptureSource =
  | "remote_share"
  | "local_share"
  | "window_capture"
  | "manual";

export type ScreenContextMode = "remote_only" | "auto_share" | "call_window" | "manual";

export type ScreenContextVisualAIMode = "off" | "diagrams" | "all";

export interface ScreenSceneEntities {
  urls: string[];
  filesAndTickets: string[];
  metrics: string[];
  terms: string[];
}

export interface MeetingScreenScene {
  id: string;
  startedAtSeconds: number;
  endedAtSeconds: number;
  dwellSeconds: number;
  presenter?: string | null;
  captureSource: ScreenCaptureSource;
  appName?: string | null;
  kind: ScreenSceneKind;
  title: string;
  ocrText: string;
  visualSummary?: string | null;
  keyPoints: string[];
  entities: ScreenSceneEntities;
  changeScore: number;
  frameCount: number;
  hasThumbnail: boolean;
}

export interface LiveScreenScenePreview {
  id: string;
  title: string;
  kind: ScreenSceneKind;
  presenter?: string | null;
  startedAtSeconds: number;
  summary?: string | null;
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
  liveFieldStreamingEnabled?: boolean;
  transcriptionLanguage: string;
  /** Up to 2 preferred languages primed for fast advance switching & multilingual model hints. */
  primedLanguages?: string[];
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

  notchHidden?: boolean;
  notchIdleVisible?: boolean;
  overlayMode?: "notch" | "panel" | string;
  dictationIndicatorStyle?: DictationIndicatorStyle;
  bottomPillLayout?: BottomPillLayout;
  /** Beta, Mac only: the Glass pill on clear glass with ink that follows the appearance. Off by default. */
  glassPillClearGlass?: boolean;
  /** Labs beta flag, Mac only: shrinks the Glass Pill into a draggable circle. Off by default. */
  glassCircleEnabled?: boolean;
  glassCircleHideWhenIdle?: boolean;
  glassCirclePositionPinned?: boolean;
  isGlassCircleAtHome?: boolean;
  /** Labs beta flag, Mac only: unlocks all dictation/meeting indicators and pill layouts. */
  labsAllIndicatorsEnabled?: boolean;
  /** Labs beta flag: shows #tags and tag controls on meetings. */
  labsMeetingTagsEnabled?: boolean;
  /** Labs beta flag: uses per-app audio ownership and speech-gated silence tracking for meeting auto-stop. */
  labsSmartAutoStopEnabled?: boolean;
  /** True when this version offers only the Glass pill (the other indicators are parked). */
  glassOnlyIndicators?: boolean;
  /** Display ID to pin all indicators to, or null to follow the active screen. */
  pinnedDisplayId?: number | null;
  /** Connected displays available for indicator pinning. */
  availableDisplays?: DisplayOption[];
  glassOrbSize?: GlassOrbSize;
  glassOrbTint?: GlassOrbTint;
  /** 0.35–1: the orb's resting opacity (full on hover). */
  glassOrbOpacity?: number;
  /** 0–1 across the screen's visible frame; (0, 0) is bottom-left. */
  glassOrbPositionX?: number;
  glassOrbPositionY?: number;
  meetingIndicatorStyle?: MeetingIndicatorStyle;
  recoverableDictationIssueNoticesEnabled?: boolean;
  dictationOrbHue?: number;
  defaultOrbHue?: number;
  soundsEnabled?: boolean;
  soundsVolume?: number;
  currentLevelName?: string;
  currentLevelNumber?: number;
  currentLevelIndex?: number;
  totalWords?: number;
  levelProgress?: number;
  wordsToNextLevel?: number | null;
  levelColors?: LevelColorOption[];

  hotkeyAlternateTriggers?: string[];
  hotkeyShortcutsLegend?: ShortcutLegendRow[];
  fnFallbackReason?: string | null;
  copyToClipboardEnabled?: boolean;
  autoSendEnabled?: boolean;
  pasteDeliveryMode?: string;
  microphoneSelection?: string;
  microphonePriorityUIDs?: string[];
  microphoneDeviceNames?: Record<string, string>;
  resolvedInputDeviceName?: string | null;
  inputRoutingMessage?: string | null;
  isLidClosed?: boolean;
  pauseMediaWhileRecording?: boolean;
  duckSystemAudioWhileRecording?: boolean;
  lowLatencyMode?: boolean;
  hotMicEnabled?: boolean;
  hotWord?: string;

  autoPunctuationEnabled?: boolean;
  removeFillersEnabled?: boolean;
  removeFalseStartsEnabled?: boolean;
  itnEnabled?: boolean;
  bulletPointsEnabled?: boolean;
  vocabularyBoostEnabled?: boolean;
  polishLevelChat?: string;
  polishLevelEmail?: string;
  polishLevelOther?: string;
  writingStyleRules?: WritingStyleRule[];
  dictationFinishingMode?: string;
  selectionTransformEnabled?: boolean;
  emailSignoffName?: string | null;
  emailSignatureEnabled?: boolean;
  cloudPersonalizationExamplesEnabled?: boolean;

  meetingRecordingEnabled?: boolean;
  meetingSummarizationEnabled?: boolean;
  meetingSummaryStyle?: string;
  meetingEnhancementMode?: string;
  meetingAutoOpenEnhancedNotes?: boolean;
  meetingAutoOpenFloatingNotes?: boolean;
  meetingAutoOpenLiveNotes?: boolean;
  meetingVoiceprintLearningEnabled?: boolean;
  meetingWebhookEnabled?: boolean;
  meetingWebhookURL?: string;
  meetingWebhookSecret?: string;
  meetingScreenContextEnabled?: boolean;
  meetingScreenContextMode?: ScreenContextMode;
  meetingScreenContextVisualAI?: ScreenContextVisualAIMode;
  meetingScreenContextSaveThumbnails?: boolean;
  screenRecordingAuthorized?: boolean;
  peopleGravatarLookupEnabled?: boolean;
  selfEmails?: string[];
  detectedSelfEmails?: string[];
  sidebarHiddenShortcuts?: string[];

  historyRetentionDays?: number;
  contextMetadataEnabled?: boolean;
  ambientContextEnabled?: boolean;
  hipaaMode?: boolean;
  crashDiagnosticsEnabled?: boolean;
  analyticsEnabled?: boolean;
  extendedTelemetryEnabled?: boolean;
  localAPIEnabled?: boolean;
  localAPIPort?: number;
  localAPIRunning?: boolean;
  autoLearnVocabularyEnabled?: boolean;
  aiCommandsEnabled?: boolean;
  aiCommandDefaultBotId?: string;
  aiCommandDefaultFolder?: string;
  aiCommandFolderBindings?: AICommandFolderBinding[];
  aiCommandReplyMode?: CommandReplyMode;
  /** Welcome cards the user closed (see welcome.ts). Missing on older builds. */
  welcomeCardsDismissed?: string[];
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
  maker?: string;
  supportedLanguages?: string[];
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
  maker?: string;
  supportedLanguages?: string[];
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
  recordedMeetingId?: string | null;
}

export interface ContinuableMeeting {
  id: string;
  title: string;
  endedAt: string;
  interrupted: boolean;
}

export type LivePhase = "detecting" | "starting" | "recording" | "processing" | "saved" | "error";

export interface LiveMeeting {
  phase: LivePhase;
  meetingId?: string | null;
  title: string | null;
  appName: string | null;
  startedAt: string | null;
  status?: string | null;
  audioHealth?: string | null;
  error?: string | null;
  micName?: string | null;
  /** While recording: true when the call's system audio is captured with the mic, false for mic-only (Room Mode). */
  systemAudio?: boolean | null;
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
  /** Matching prior meeting when resuming/rejoining a detected call. */
  continuingMeetingId?: string | null;
  continuingMeetingTitle?: string | null;
  /** The meeting closed: recording stops at this time unless you go back in or keep recording. */
  autoStopAt?: string | null;
  /** Reason code for the active auto-stop countdown (for example, tracked_app_audio_ended or continuous_silence). */
  autoStopReason?: string | null;
  /** Companion saved-state filing summary & triage prompt. */
  savedMeetingId?: string | null;
  savedFolderId?: string | null;
  savedFolderName?: string | null;
  savedFiledReason?: string | null;
  savedSuggestions?: Suggestion[] | null;
  savedFolders?: FolderSummary[] | null;
  savedFilingDismissed?: boolean | null;
  savedCompanyId?: string | null;
  savedCompanyName?: string | null;
  savedCompanyDomain?: string | null;
  savedRuleCompanyHasOffer?: boolean;
  aiEngineId?: string | null;
  aiEngineLabel?: string | null;
  screenContextEnabled?: boolean;
  screenShareActive?: boolean;
  screenCapturePaused?: boolean;
  screenSharePresenter?: string | null;
  screenSceneCount?: number;
  latestScreenScene?: LiveScreenScenePreview | null;
}

export interface SpeakerVoiceStatus {
  speakerKey: string;
  state: "confirmed" | "suggested" | "unknown";
  displayName?: string | null;
  email?: string | null;
  confidence?: number | null;
  voiceKnown: boolean;
  reason?: string | null;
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
  actionItems: { id?: string; text: string; owner: string | null; due: string | null; done: boolean; seconds: number | null }[];
  bookmarks: { label: string; seconds: number }[];
  /** Markdown: "**Speaker** (m:ss)" then the words, per turn. */
  transcript: string | null;
  hasRefinedTranscript: boolean;
  hasAudio: boolean;
  folderId: string | null;
  filedReason?: string | null;
  pinned?: boolean;
  templateId?: string | null;
  speakerAliases?: Record<string, string>;
  speakerStatuses?: SpeakerVoiceStatus[];
  voiceIdEnabled?: boolean;
  meetingTagsEnabled?: boolean;
  appleNotesSynced?: boolean;
  enhancedNotesEngine?: string | null;
  isEnhancingNotes?: boolean;
  canContinue?: boolean;
  screenScenes?: MeetingScreenScene[];
}

export interface MeetingNotesConflictResult {
  notesConflict: true;
  latest: MeetingDetail;
}

export type MeetingUpdateResult = MeetingDetail | MeetingNotesConflictResult;

export function isMeetingNotesConflict(
  result: MeetingUpdateResult,
): result is MeetingNotesConflictResult {
  return "notesConflict" in result;
}

export interface AppleNotesStatus {
  enabled: boolean;
  folderName: string;
  accountName: string;
  includeTranscript: boolean;
  availableAccounts: string[];
  permissionStatus: "authorized" | "notDetermined" | "denied" | "notesNotRunning";
  isSyncing: boolean;
  progressCompleted: number;
  progressTotal: number;
  syncedCount: number;
  totalCount: number;
  lastSyncedAt: string | null;
  lastSummary: string | null;
  lastError: string | null;
}

export interface AppleNotesMeetingSyncResult {
  ok: boolean;
  synced: boolean;
  skipped: boolean;
  action: string | null;
  error: string | null;
}

export interface LocalSyncPairedDevice {
  deviceId: string;
  deviceName: string;
  pairedAt: string;
  lastSyncedAt?: string | null;
}

export interface LocalSyncPairingSession {
  payloadUri: string;
  qrDataUrl?: string | null;
  expiresAt: string;
  serviceName: string;
  directHost?: string | null;
  directPort?: number | null;
}

export interface LocalSyncStatus {
  enabled: boolean;
  isRunning: boolean;
  serviceName?: string | null;
  listeningPort?: number | null;
  pairedDevices: LocalSyncPairedDevice[];
  activePairing?: LocalSyncPairingSession | null;
  lastSyncedAt?: string | null;
  lastSummary?: string | null;
  lastError?: string | null;
  pendingTranscriptions: number;
  isTranscribingMobileAudio: boolean;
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
  recentContinuable?: ContinuableMeeting | null;
}

export interface CompanyLinkUndo {
  targetCompanyId?: string | null;
  addedDomain?: string | null;
  previousDomainOwnerId?: string | null;
  previousDomainOwnerIndex?: number | null;
  carriedExcludedEmails?: string[] | null;
  email?: string | null;
  previousExplicitCompanyId?: string | null;
  wasExcluded?: boolean;
  createdTargetCompany?: boolean;
  previousTargetHidden?: boolean | null;
  previousTargetExplicit?: boolean | null;
  expectedCompanyId?: string | null;
  expectsUnlinked?: boolean;
  expectedRevision?: number | null;
}

interface Methods {
  "home.snapshot": { params: undefined; result: HomeSnapshot };
  "settings.get": { params: undefined; result: QuickSettings };
  "settings.set": { params: { key: keyof QuickSettings; value: boolean }; result: QuickSettings };
  "settings.full": { params: undefined; result: FullSettings };
  "settings.update": {
    params: { patch: Partial<Record<string, boolean | number | string | string[] | AICommandFolderBinding[] | WritingStyleRule[] | null>> };
    result: FullSettings;
  };
  "item.copy": { params: { id: string }; result: { ok: boolean } };
  "item.delete": { params: { id: string }; result: { ok: boolean } };
  "clipboard.write": { params: { text: string }; result: { ok: boolean } };
  "clipboard.read": { params: undefined; result: { text: string | null } };
  "app.exportDiagnostics": { params: undefined; result: { ok: boolean } };
  /** Opens the Resonant Discord community in the browser. Swift owns the URL. */
  "app.openCommunity": { params: undefined; result: { ok: boolean } };
  "app.ready": { params: undefined; result: { ok: boolean } };
  "app.updateState": { params: undefined; result: AppUpdateState };
  "app.checkForUpdates": { params: undefined; result: { ok: boolean } };
  "app.relaunchForUpdate": { params: undefined; result: { ok: boolean } };
  "meetings.today": { params: undefined; result: MeetingsToday };
  "meetings.record": { params: { eventId?: string; forceNew?: boolean }; result: MeetingsToday };
  "meetings.joinAndRecord": { params: { eventId?: string; forceNew?: boolean }; result: MeetingsToday };
  "meetings.continue": { params: { meetingId: string }; result: MeetingsToday };
  "meetings.stop": { params: undefined; result: MeetingsToday };
  /** "Not now" on a detected meeting: hides it and stops re-prompting for it. */
  "meetings.dismiss": { params: { eventId?: string } | undefined; result: MeetingsToday };
  "meetings.setEventHidden": { params: { eventId: string; hidden: boolean }; result: MeetingsToday };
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
  "meetings.recipes": { params: undefined; result: AskRecipe[] };
  "meetings.saveRecipe": { params: { id?: string; title: string; prompt: string }; result: AskRecipe[] };
  "meetings.deleteRecipe": { params: { id: string }; result: AskRecipe[] };
  /** With `meetingId`, asks a saved meeting; without, the one recording now. */
  "meetings.ask": { params: { question?: string; recipe?: string; meetingId?: string }; result: AskAnswer };
  "meetings.notes": { params: { text: string; session?: string | null }; result: { ok: boolean } };
  "meetings.fileSaved": { params: { meetingId?: string; folderId?: string | null; newFolderName?: string; dismiss?: boolean; createRuleCompanyId?: string }; result: MeetingsToday };
  "mcp.status": { params: undefined; result: MCPStatus };
  "mcp.setEnabled": { params: { enabled: boolean }; result: MCPStatus };
  "mcp.refresh": { params: undefined; result: MCPStatus };
  "mcp.check": { params: undefined; result: MCPCheck };
  "mcp.register": { params: { id: string }; result: MCPCheck };
  "mcp.openClient": { params: { id: string; prompt?: string; folderPath?: string }; result: ClientLaunchResult };
  "mcp.remoteStatus": { params: undefined; result: RemoteMCPStatus };
  "mcp.remoteConfigure": { params: RemoteMCPConfigureParams; result: RemoteMCPStatus };
  "mcp.remoteRotateToken": { params: undefined; result: RemoteMCPStatus };
  "mcp.remoteRotatePairingCode": { params: undefined; result: RemoteMCPStatus };
  "mcp.remoteRevokeClient": { params: { id?: string; all?: boolean }; result: RemoteMCPStatus };
  "memo.record": { params: undefined; result: { isRecording: boolean; startedAt: string | null; source?: AudioSource | null; micName?: string | null } };
  "memo.stop": { params: undefined; result: { isRecording: boolean; startedAt: string | null; source?: AudioSource | null; micName?: string | null } };
  "commands.run": { params: { prompt: string; botId?: string; folderPath?: string }; result: ClientLaunchResult };
  "commands.pickFolder": { params: undefined; result: { path: string | null } };
  "commands.targets": { params: undefined; result: CommandTarget[] };
  "commands.webhooks.list": { params: undefined; result: CommandWebhookDTO[] };
  "commands.webhooks.save": { params: SaveCommandWebhookParams; result: CommandWebhookDTO[] };
  "commands.webhooks.delete": { params: { id: string }; result: CommandWebhookDTO[] };
  "commands.webhooks.test": { params: { id?: string; draft?: SaveCommandWebhookParams; prompt?: string }; result: CommandWebhookTestResult };
  "commands.pairing.start": { params: { preset: CommandWebhookPreset; launchApp?: boolean }; result: CommandPairingStartResult };
  "commands.pairing.pending": { params: undefined; result: { pending: CommandPairingPayload | null; error?: string | null } };
  "commands.pairing.cancel": { params: { sessionId?: string }; result: { ok: boolean } };
  "appleNotes.status": { params: undefined; result: AppleNotesStatus };
  "appleNotes.configure": { params: { enabled?: boolean; folderName?: string; accountName?: string; includeTranscript?: boolean }; result: AppleNotesStatus };
  "appleNotes.syncAll": { params: { force?: boolean } | undefined; result: AppleNotesStatus };
  "appleNotes.syncMeeting": { params: { id: string; force?: boolean }; result: AppleNotesMeetingSyncResult };
  "appleNotes.openNote": { params: { id: string }; result: { ok: boolean } };
  "appleNotes.openFolder": { params: undefined; result: { ok: boolean } };
  "appleNotes.openPrivacy": { params: undefined; result: { ok: boolean } };
  "localSync.status": { params: undefined; result: LocalSyncStatus };
  "localSync.setEnabled": { params: { enabled: boolean }; result: LocalSyncStatus };
  "localSync.startPairing": { params: undefined; result: LocalSyncStatus };
  "localSync.cancelPairing": { params: undefined; result: LocalSyncStatus };
  "localSync.unpairDevice": { params: { deviceId: string }; result: LocalSyncStatus };
  "dictionary.list": { params: undefined; result: DictionaryEntry[] };
  "dictionary.add": { params: { spoken?: string; written: string }; result: DictionaryEntry[] };
  "dictionary.delete": { params: { id: string }; result: DictionaryEntry[] };
  "vault.info": { params: undefined; result: VaultInfo };
  "vault.reveal": { params: { path?: string } | undefined; result: { ok: boolean } };
  "import.sources": { params: undefined; result: ImportSource[] };
  "import.run": { params: { source: ImportSource["id"]; apiKey?: string }; result: { imported: number; skipped: number } };
  "companion.mode": { params: { mode: CompanionMode | "close" | "open-main" }; result: { ok: boolean } };
  "org.createFolder": { params: { name: string; emoji?: string | null; itemId?: string; origin?: string; templateId?: string }; result: { ok: boolean; folderId?: string } };
  "org.renameFolder": { params: { folderId: string; name: string; emoji?: string | null }; result: { ok: boolean } };
  "org.deleteFolder": { params: { folderId: string }; result: { ok: boolean } };
  "org.addToFolder": { params: { itemId: string; folderId: string }; result: { ok: boolean } };
  "org.removeFromFolder": { params: { itemId: string; folderId: string }; result: { ok: boolean } };
  "org.setTags": { params: { itemId: string; tags: string[] }; result: { ok: boolean } };
  "org.autoTag": { params: { itemId: string }; result: { ok: boolean; tags: string[] } };
  "org.renameTag": { params: { oldName: string; newName: string }; result: { ok: boolean } };
  "org.deleteTag": { params: { name: string }; result: { ok: boolean } };
  "org.setPersonCompany": {
    params: { email: string; companyId: string | null; companyName?: string };
    result: { ok: boolean; companyId?: string | null; changed?: boolean; undo?: CompanyLinkUndo | null };
  };
  "org.addCompanyDomain": {
    params: { companyId: string; domain: string; email?: string };
    result: { ok: boolean; changed?: boolean; undo?: CompanyLinkUndo | null };
  };
  "org.removeCompanyDomain": {
    params: { companyId: string; domain: string };
    result: { ok: boolean; companyId?: string | null };
  };
  "org.undoCompanyLink": {
    params: CompanyLinkUndo;
    result: { ok: boolean; companyId?: string | null; changed?: boolean };
  };
  "org.mergeCompanies": { params: { fromId: string; intoId: string }; result: { ok: boolean } };
  "org.mergePeople": {
    params: { primaryKey: string; sourceKeys: string[]; displayName?: string; rejectedKeys?: string[] };
    result: MergePeopleResult;
  };
  "org.undoMergePeople": {
    params: { undoToken: string };
    result: { ok: boolean; primaryKey?: string | null; restored?: boolean };
  };
  "org.unmergePersonAlias": {
    params: { primaryKey: string; aliasKey: string };
    result: { ok: boolean; changed?: boolean };
  };
  "org.dismissPersonMerge": { params: { keys: string[] }; result: { ok: boolean } };
  "org.setSelf": { params: { email: string; isSelf: boolean }; result: { ok: boolean } };
  "org.hideEntity": { params: { kind: "company" | "person"; key: string; hidden: boolean }; result: { ok: boolean } };
  "org.addRule": { params: { folderId: string; kind: FilingRuleKind; value: string }; result: { ok: boolean; folderId?: string; ruleId?: string } };
  "org.removeRule": { params: { ruleId: string }; result: { ok: boolean } };
  "org.setEntityRule": {
    params: { kind: FilingRuleKind; value: string; folderId: string | null; applyToExisting?: boolean; maxAffectedCount?: number };
    result: {
      ok: boolean;
      changed?: boolean;
      filedCount?: number;
      ruleUndo?: EntityRuleUndo | null;
      confirmationRequired?: boolean;
      affectedCount?: number;
    };
  };
  "org.undoEntityRule": {
    params: EntityRuleUndo;
    result: { ok: boolean; changed?: boolean; restoredCount?: number };
  };
  "org.dismissFilingSuggestion": { params: { meetingId: string }; result: { ok: boolean } };
  "org.dismissRuleOffer": { params: { companyId: string }; result: { ok: boolean } };
  "org.dismissPersonLink": { params: { companyId: string; email: string }; result: { ok: boolean } };
  "org.setSidebarOrder": { params: { section: SidebarSection; sort?: SidebarSortMode; order?: string[] }; result: { ok: boolean; sidebarOrder?: SidebarOrder } };
  "org.setHidden": { params: { section: HideableSection; keys: string[]; hidden: boolean }; result: { ok: boolean; sidebarOrder?: SidebarOrder } };
  "ui.setSidebarPrefs": { params: { collapsedSections?: string[]; hiddenShortcuts?: string[] }; result: { ok: boolean } };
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
  /** PNG data URLs of person avatars (custom upload / macOS Contacts / optional Gravatar), keyed by normalized email. */
  "icons.people": { params: { emails: string[] }; result: Record<string, string> };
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
  "models.ensureSpeakers": { params: undefined; result: ModelsSnapshot };
  "ai.status": { params: { forceRefresh?: boolean } | undefined; result: AIStatus };
  "ai.update": { params: AIUpdate; result: AIStatus };
  "ai.clearKey": { params: { target: "byok" | "local_ai" }; result: AIStatus };
  "ai.test": { params: undefined; result: AITestResult };
  "support.submit": { params: { kind: "support" | "bug" | "feature" | "team"; severity?: string; message: string; email?: string; includeDiagnostics?: boolean }; result: { ok: boolean; ticketId: string; state: string; t3Dispatched: boolean; diagnosticsAttached?: boolean } };
  "mic.refresh": { params: undefined; result: FullSettings };
  "mic.reorder": { params: { uids: string[] }; result: FullSettings };
  "mic.forget": { params: { uid: string }; result: FullSettings };
  "mic.testStart": { params: undefined; result: { ok: boolean } };
  "mic.testStop": { params: undefined; result: { ok: boolean } };
  "diagnostics.pasteTest": { params: { text?: string }; result: PasteDiagnosticReport };
  "account.signIn": { params: undefined; result: { ok: boolean } };
  "account.signOut": { params: undefined; result: FullSettings };
  "onboarding.reopen": { params: { step?: string }; result: { ok: boolean } };
  "voice.status": { params: undefined; result: VoiceProfileStatus };
  "voice.mergeSuggestions": { params: undefined; result: VoiceMergeOverviewDTO };
  "voice.enrollStart": { params: undefined; result: VoiceProfileStatus };
  "voice.enrollSave": { params: undefined; result: VoiceProfileStatus };
  "voice.enrollCancel": { params: undefined; result: VoiceProfileStatus };
  "voice.deleteProfile": { params: undefined; result: VoiceProfileStatus };
  "voice.resetVoiceprints": { params: undefined; result: VoiceProfileStatus };
  "smartLinks.list": { params: undefined; result: SmartLinkDTO[] };
  "smartLinks.add": { params: { trigger: string; url: string; label?: string; isEnabled?: boolean }; result: SmartLinkDTO[] };
  "smartLinks.update": { params: { id: string; trigger?: string; url?: string; label?: string; isEnabled?: boolean }; result: SmartLinkDTO[] };
  "smartLinks.delete": { params: { id: string }; result: SmartLinkDTO[] };
  "personalization.status": { params: undefined; result: PersonalizationStatus };
  "personalization.setCloudExamples": { params: { enabled: boolean }; result: PersonalizationStatus };
  "personalization.toggleEntity": { params: { id: string; action: "pin" | "suppress"; isSuppressed?: boolean }; result: PersonalizationStatus };
  "personalization.togglePreference": { params: { id: string; isSuppressed: boolean }; result: PersonalizationStatus };
  "personalization.reset": { params: undefined; result: PersonalizationStatus };
  "meetings.update": {
    params: {
      id: string;
      customTitle?: string | null;
      userNotes?: string | null;
      postMeetingNotes?: string | null;
      expectedUserNotes?: string | null;
      expectedPostMeetingNotes?: string | null;
      pinned?: boolean;
      folderId?: string | null;
    };
    result: MeetingUpdateResult;
  };
  "meetings.toggleActionItem": { params: { id: string; actionItemId?: string; text: string; owner?: string | null; due?: string | null; done?: boolean; seconds?: number | null }; result: MeetingDetail };
  "meetings.renameSpeaker": { params: { id: string; speakerKey: string; label: string; confirmVoice?: boolean; rememberVoice?: boolean }; result: MeetingDetail };
  "meetings.regenerateNotes": { params: { id: string; templateId?: string | null }; result: MeetingDetail };
  "meetings.importAudio": { params: undefined; result: { ok: boolean } };
  "meetings.captureScreenNow": {
    params: { label?: string } | undefined;
    result: { ok: boolean; scene: MeetingScreenScene | null; error?: string | null };
  };
  "meetings.screenImage": {
    params: { meetingId: string; sceneId: string };
    result: { dataUrl: string | null };
  };
  "meetings.requestScreenPermission": {
    params: undefined;
    result: { authorized: boolean };
  };
  "meetings.setScreenCapturePaused": {
    params: { paused: boolean };
    result: { ok: boolean; paused: boolean };
  };
  "templates.list": { params: undefined; result: MeetingTemplateDTO[] };
  "templates.save": { params: { id?: string; name: string; summary?: string; iconName?: string; sections: MeetingTemplateSectionDTO[] }; result: MeetingTemplateDTO[] };
  "templates.delete": { params: { id: string }; result: MeetingTemplateDTO[] };
  "webhooks.deliveries": { params: undefined; result: WebhookDeliveryDTO[] };
  "webhooks.retry": { params: { id: string }; result: WebhookDeliveryDTO[] };
  "insights.snapshot": { params: { range?: InsightsTimeRange | string }; result: InsightsSnapshot };
  "privacy.excludedApps": { params: undefined; result: PrivacyExcludedApps };
  "privacy.addExcludedApp": { params: { bundleId: string }; result: PrivacyExcludedApps };
  "privacy.removeExcludedApp": { params: { bundleId: string }; result: PrivacyExcludedApps };
  "vault.revealArchive": { params: undefined; result: { ok: boolean } };
  "workspace.clear": { params: undefined; result: { ok: boolean } };
  "memory.status": { params: undefined; result: MemoryStatus };
  "memory.rebuild": { params: undefined; result: MemoryStatus };
  "memory.clearAndPause": { params: undefined; result: MemoryStatus };
  "memory.resume": { params: undefined; result: MemoryStatus };
  "onboarding.state": { params: undefined; result: OnboardingSnapshot };
  "onboarding.setStep": { params: { step: string }; result: OnboardingSnapshot };
  "onboarding.requestPermission": { params: { kind: "microphone" | "accessibility" | "inputMonitoring" }; result: OnboardingSnapshot };
  "onboarding.selectTrigger": { params: { trigger: string }; result: OnboardingSnapshot };
  "onboarding.selectMic": { params: { selection: string }; result: OnboardingSnapshot };
  "onboarding.downloadModel": { params: undefined; result: OnboardingSnapshot };
  "onboarding.skipPractice": { params: undefined; result: OnboardingSnapshot };
  "onboarding.finish": { params: { enableAgentAccess?: boolean }; result: { ok: boolean } };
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
  | { name: "recording.changed"; payload: { isRecording: boolean; startedAt: string | null; source?: AudioSource | null; micName?: string | null } }
  | { name: "mic.level"; payload: { level: number; active?: boolean; source?: AudioSource | null; micName?: string | null } }
  | { name: "meeting.changed"; payload: null }
  | { name: "companion.mode"; payload: { mode: CompanionMode } }
  | { name: "meeting.level"; payload: { me: number; them: number } }
  | { name: "mcp.changed"; payload: MCPStatus | null }
  | { name: "mcp.remoteChanged"; payload: RemoteMCPStatus }
  | { name: "models.changed"; payload: ModelsSnapshot }
  | { name: "nav.open"; payload: WebNavigationRoute }
  | { name: "update.changed"; payload: AppUpdateState }
  | { name: "mic.testLevel"; payload: { level: number; status: string } }
  | { name: "voice.enrollState"; payload: VoiceProfileStatus }
  | { name: "onboarding.changed"; payload: OnboardingSnapshot }
  | { name: "appleNotes.changed"; payload: AppleNotesStatus }
  | { name: "localSync.changed"; payload: LocalSyncStatus }
  | { name: "commands.pairing"; payload: CommandPairingPayload | null }
  | { name: "icons.peopleChanged"; payload: null }
  | { name: "voice.suggestionsChanged"; payload: null };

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
  "clipboard.read",
  "app.exportDiagnostics",
  "app.openCommunity",
  "app.ready",
  "app.updateState",
  "app.checkForUpdates",
  "app.relaunchForUpdate",
  "meetings.today",
  "meetings.record",
  "meetings.joinAndRecord",
  "meetings.continue",
  "meetings.stop",
  "meetings.dismiss",
  "meetings.setEventHidden",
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
  "meetings.saveRecipe",
  "meetings.deleteRecipe",
  "meetings.ask",
  "meetings.notes",
  "meetings.fileSaved",
  "meetings.update",
  "meetings.toggleActionItem",
  "meetings.renameSpeaker",
  "meetings.regenerateNotes",
  "meetings.importAudio",
  "meetings.captureScreenNow",
  "meetings.screenImage",
  "meetings.requestScreenPermission",
  "meetings.setScreenCapturePaused",
  "templates.list",
  "templates.save",
  "templates.delete",
  "webhooks.deliveries",
  "webhooks.retry",
  "mcp.status",
  "mcp.setEnabled",
  "mcp.refresh",
  "mcp.check",
  "mcp.register",
  "mcp.openClient",
  "mcp.remoteStatus",
  "mcp.remoteConfigure",
  "mcp.remoteRotateToken",
  "mcp.remoteRotatePairingCode",
  "mcp.remoteRevokeClient",
  "memo.record",
  "memo.stop",
  "commands.run",
  "commands.pickFolder",
  "commands.targets",
  "commands.webhooks.list",
  "commands.webhooks.save",
  "commands.webhooks.delete",
  "commands.webhooks.test",
  "commands.pairing.start",
  "commands.pairing.pending",
  "commands.pairing.cancel",
  "appleNotes.status",
  "appleNotes.configure",
  "appleNotes.syncAll",
  "appleNotes.syncMeeting",
  "appleNotes.openNote",
  "appleNotes.openFolder",
  "appleNotes.openPrivacy",
  "localSync.status",
  "localSync.setEnabled",
  "localSync.startPairing",
  "localSync.cancelPairing",
  "localSync.unpairDevice",
  "dictionary.list",
  "dictionary.add",
  "dictionary.delete",
  "vault.info",
  "vault.reveal",
  "vault.revealArchive",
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
  "org.renameTag",
  "org.deleteTag",
  "org.setPersonCompany",
  "org.addCompanyDomain",
  "org.removeCompanyDomain",
  "org.undoCompanyLink",
  "org.mergeCompanies",
  "org.mergePeople",
  "org.undoMergePeople",
  "org.unmergePersonAlias",
  "org.dismissPersonMerge",
  "org.setSelf",
  "org.hideEntity",
  "org.addRule",
  "org.removeRule",
  "org.setEntityRule",
  "org.undoEntityRule",
  "org.dismissFilingSuggestion",
  "org.dismissRuleOffer",
  "org.dismissPersonLink",
  "org.setSidebarOrder",
  "org.setHidden",
  "ui.setSidebarPrefs",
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
  "icons.people",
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
  "models.ensureSpeakers",
  "ai.status",
  "ai.update",
  "ai.clearKey",
  "ai.test",
  "mic.refresh",
  "mic.reorder",
  "mic.forget",
  "mic.testStart",
  "mic.testStop",
  "diagnostics.pasteTest",
  "account.signIn",
  "account.signOut",
  "onboarding.reopen",
  "voice.status",
  "voice.mergeSuggestions",
  "voice.enrollStart",
  "voice.enrollSave",
  "voice.enrollCancel",
  "voice.deleteProfile",
  "voice.resetVoiceprints",
  "smartLinks.list",
  "smartLinks.add",
  "smartLinks.update",
  "smartLinks.delete",
  "personalization.status",
  "personalization.setCloudExamples",
  "personalization.toggleEntity",
  "personalization.togglePreference",
  "personalization.reset",
  "insights.snapshot",
  "privacy.excludedApps",
  "privacy.addExcludedApp",
  "privacy.removeExcludedApp",
  "workspace.clear",
  "memory.status",
  "memory.rebuild",
  "memory.clearAndPause",
  "memory.resume",
  "onboarding.state",
  "onboarding.setStep",
  "onboarding.requestPermission",
  "onboarding.selectTrigger",
  "onboarding.selectMic",
  "onboarding.downloadModel",
  "onboarding.skipPractice",
  "onboarding.finish",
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
  "mcp.remoteChanged",
  "models.changed",
  "nav.open",
  "update.changed",
  "mic.testLevel",
  "voice.enrollState",
  "onboarding.changed",
  "appleNotes.changed",
  "localSync.changed",
  "commands.pairing",
  "icons.peopleChanged",
  "voice.suggestionsChanged",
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
  ...params: Methods[M]["params"] extends undefined
    ? []
    : undefined extends Methods[M]["params"]
      ? [Methods[M]["params"]?]
      : [Methods[M]["params"]]
): Promise<Methods[M]["result"]> {
  const handler = window.webkit?.messageHandlers?.resonant;
  if (!handler) {
    // Dead code in production builds, so the mocks are never bundled.
    if (import.meta.env.DEV) {
      // The Playwright suite (e2e/settings.e2e.mjs) reads the requests the UI sends.
      (window as { __resonantCallLog?: { method: string; params: unknown }[] }).__resonantCallLog?.push({ method, params: params[0] ?? null });
      const { mock } = await import("./mockBridge");
      return mock(method, params[0]) as Promise<Methods[M]["result"]>;
    }
    throw new Error("Resonant native bridge unavailable");
  }
  const raw = await handler.postMessage({ method, params: params[0] ?? null });
  return (typeof raw === "string" ? JSON.parse(raw) : raw) as Methods[M]["result"];
}
