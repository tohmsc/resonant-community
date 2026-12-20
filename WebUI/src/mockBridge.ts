// Mock bridge for the Vite dev server and the design canvas.
//
// Only `call()` in bridge.ts loads this, through a dynamic import behind
// `import.meta.env.DEV`, so none of it (sample people, emails, meetings)
// ships in the production bundle (WebUIBundle/index.html).

import { getProjectMeetings, mergeTagLists, topicTags } from "./organization";
import { buildMockRemoteMcpStatus, mockRemoteMcpCall } from "./mockRemoteMcp";
import type {
  AIBYOKProvider,
  AIEngineResolution,
  AIStatus,
  AITestResult,
  AIUpdate,
  AppleNotesMeetingSyncResult,
  AppleNotesStatus,
  LocalSyncStatus,
  AskAnswer,
  AskRecipe,
  CalendarState,
  CompanyLinkUndo,
  CompanyMemberSummary,
  DictionaryEntry,
  DisplayOption,
  EntityRuleUndo,
  FullSettings,
  HomeSnapshot,
  ImportSource,
  InsightsSnapshot,
  MCPCheck,
  MCPClientInfo,
  MCPStatus,
  MeetingDetail,
  MeetingScreenScene,
  MeetingTemplateDTO,
  MeetingsToday,
  ModelsSnapshot,
  MovedMeetingUndo,
  OnboardingSnapshot,
  PersonSummary,
  PersonalizationStatus,
  WritingAutoBullets,
  WritingOpeningCase,
  WritingStyleRule,
  WritingStyleScope,
  WritingTrailingPeriod,
  MemoryStatus,
  PreviousRuleSnapshot,
  PrivacyExcludedApps,
  ProjectTemplateSummary,
  CompanySummary,
  FilingRuleDTO,
  LearnedVoiceprintDTO,
  MergePeopleResult,
  QuickSettings,
  SmartLinkDTO,
  Suggestion,
  VaultInfo,
  VoiceMergeMemberDTO,
  VoiceMergeOverviewDTO,
  VoiceMergePairEvidenceDTO,
  VoiceMergeSuggestionDTO,
  VoiceProfileStatus,
  WebhookDeliveryDTO,
  AudioSource,
  ClientLaunchResult,
  CommandPairingPayload,
  CommandPairingStartResult,
  CommandTarget,
  CommandWebhookDTO,
  CommandWebhookPreset,
  CommandWebhookTestResult,
  SaveCommandWebhookParams,
  SidebarOrder,
  SidebarSection,
  SidebarSortMode,
} from "./bridge";
import { buildAgentSetupInstructions, resolveCommandTarget, validateWebhookUrl, webhookEndpointOrigin } from "./commands";
import { applySidebarOrderUpdate, DEFAULT_SIDEBAR_ORDER, normalizeSidebarOrder, sortSidebarItems } from "./sidebarOrder";
import { normalizeFolderEmoji } from "./components/FolderEmoji";

const today = (h: number, m: number) => {
  const d = new Date();
  d.setHours(h, m, 0, 0);
  return d.toISOString();
};
const yesterday = (h: number, m: number) => {
  const d = new Date();
  d.setDate(d.getDate() - 1);
  d.setHours(h, m, 0, 0);
  return d.toISOString();
};

const dictating = new URLSearchParams(location.search).has("dictating");

export const MOCK_SNAPSHOT: HomeSnapshot = {
  firstName: "Thomas",
  wordsToday: 1840,
  counts: { dictation: 214, meeting: 31, memo: 12, command: 2 },
  isRecording: dictating,
  recordingStartedAt: dictating ? new Date(Date.now() - 4200).toISOString() : null,
  activeMicName: dictating ? "MacBook Pro Microphone" : null,
  activeAudioSource: dictating ? "dictation" : null,
  items: [
    { id: "1", kind: "dictation", title: "", text: "Ship phase five once the paste rollback guard is green, then cut the beta.", date: today(14, 32), appName: "Slack", bundleId: "com.tinyspeck.slackmacgap", url: null, durationSeconds: 9, wordCount: 21 },
    { id: "2", kind: "meeting", title: "Weekly with Nik — onboarding drop-off", text: "Biggest drop is still step three.", notesPreview: "Biggest drop is still step three; Nik to add live mic meter before first dictation.", hasNotes: true, hasTranscript: true, date: today(13, 58), appName: "Google Meet", bundleId: null, url: null, durationSeconds: 2460, wordCount: 5210, people: [{ name: "Nik Weber", email: "nik@speedinvest.com" }, { name: "Sara Kim", email: "sara@speedinvest.com" }, { name: "Thomas", email: "thomas@supercenter.app" }] },
    { id: "3", kind: "dictation", title: "", text: "Running ten minutes late, start without me and I'll catch up on the notes.", date: today(13, 2), appName: "WhatsApp", bundleId: "net.whatsapp.WhatsApp", url: null, durationSeconds: 5, wordCount: 15 },
    { id: "4", kind: "dictation", title: "", text: "Hi Jev, attaching the sanitized diagnostic report from this morning.", date: today(12, 40), appName: "Google Chrome", bundleId: "com.google.Chrome", url: "https://mail.proton.me/u/0/inbox", durationSeconds: 8, wordCount: 17 },
    { id: "5", kind: "dictation", title: "", text: "Conductor workspaces should start from origin main, not the local branch.", date: today(12, 10), appName: "Dia", bundleId: "company.thebrowser.dia", url: "https://linear.app/resonant/issue/RES-412", durationSeconds: 6, wordCount: 14 },
    { id: "6", kind: "dictation", title: "", text: "Can you send me the signed copy when you get a sec?", date: today(11, 52), appName: "Signal", bundleId: "org.whispersystems.signal-desktop", url: null, durationSeconds: 4, wordCount: 12 },
    { id: "7", kind: "memo", title: "The mark is the watermark on every dictation", text: "Walking note about the brand.", date: today(11, 47), appName: null, bundleId: null, url: null, durationSeconds: 134, wordCount: 310 },
    { id: "8", kind: "dictation", title: "", text: "Landing Friday, dinner Saturday works.", date: today(10, 15), appName: "Telegram", bundleId: "ru.keepcoder.Telegram", url: null, durationSeconds: 3, wordCount: 6 },
    { id: "9", kind: "meeting", title: "Investor update — Q4", text: "", notesPreview: null, hasNotes: false, hasTranscript: true, date: today(9, 0), appName: "Zoom", bundleId: null, url: null, durationSeconds: 1800, wordCount: 4100, people: [{ name: "Nik Weber", email: "nik@speedinvest.com" }, { name: "Lena Ortiz", email: "lena@oldendorff.com" }, { name: "Thomas", email: "thomas@supercenter.app" }] },
    { id: "10", kind: "meeting", title: "Design review — monochrome canvas", text: "", notesPreview: "Aligned on monochrome hairline surfaces and 4px grid tokens.", hasNotes: true, hasTranscript: true, date: yesterday(16, 0), appName: "Teams", bundleId: null, url: null, durationSeconds: 1800, wordCount: 3900, people: [{ name: "Lena Ortiz", email: "lena@oldendorff.com" }, { name: "Marc Ruiz", email: "marc@oldendorff.com" }, { name: "Sara Lindqvist", email: "sara@linear.app" }, { name: "Paula Chen", email: "paula@stripe.com" }, { name: "Thomas", email: "thomas@supercenter.app" }] },
    { id: "13", kind: "meeting", title: "Alex <> Thomas — Acme rollout", text: "", notesPreview: "Agreed to pilot SSO and speaker labels with Acme's onboarding cohort.", hasNotes: true, hasTranscript: true, date: yesterday(15, 10), appName: "Google Meet", bundleId: null, url: null, durationSeconds: 2100, wordCount: 4450, people: [{ name: "Alex Chen", email: "alex@acme.com" }, { name: "Thomas", email: "thomas@supercenter.app" }] },
    { id: "14", kind: "meeting", title: "Advisory check-in (NewCo)", text: "", notesPreview: "Reviewed pricing tiers for NewCo launch.", hasNotes: true, hasTranscript: true, date: yesterday(14, 20), appName: "Zoom", bundleId: null, url: null, durationSeconds: 1620, wordCount: 3180, people: [{ name: "Alex C.", email: "alex@newco.com" }, { name: "Thomas", email: "thomas@supercenter.app" }] },
    { id: "15", kind: "meeting", title: "Coffee & catch-up", text: "", notesPreview: null, hasNotes: false, hasTranscript: true, date: yesterday(10, 45), appName: "Google Meet", bundleId: null, url: null, durationSeconds: 1200, wordCount: 2450, people: [{ name: "Alex Chen", email: "alex.chen@gmail.com" }, { name: "Thomas", email: "thomas@supercenter.app" }] },
    { id: "11", kind: "dictation", title: "", text: "Move the hole into the notch and keep the dot rings as the mark.", date: yesterday(11, 20), appName: "Claude", bundleId: "com.anthropic.claudefordesktop", url: null, durationSeconds: 7, wordCount: 15 },
    { id: "12", kind: "dictation", title: "", text: "Thanks for the intro, looping in Sara.", date: yesterday(10, 5), appName: "Mail", bundleId: "com.apple.mail", url: null, durationSeconds: 3, wordCount: 7 },
    { id: "c1", kind: "command", title: "", text: "Create a new PR with all the uncommitted changes in the UI branch and summarize the visual fixes.", date: today(13, 45), appName: "Claude Code", bundleId: "claude-code", url: null, folderPath: "~/Code/resonant", durationSeconds: 8, wordCount: 17 },
    { id: "c2", kind: "command", title: "", text: "Check open linear issues assigned to me and summarize what's blocking release.", date: yesterday(17, 15), appName: "OpenClaw", bundleId: "openclaw", url: null, folderPath: "~/Code/ops-agent", durationSeconds: 6, wordCount: 12, replyText: "2 blockers found: ENG-412 (Windows signing cert renewal) and ENG-418 (Cmd+Shift hotkey focus guard).", commandSteps: ["Querying Linear workspace…", "Checking release milestone…"] },
  ],
};

const minutesFromNow = (m: number) => new Date(Date.now() + m * 60_000).toISOString();

const mockLive: {
  paused: boolean;
  screenCapturePaused: boolean;
  micUid: string | null;
  recordingOverride: boolean;
  continuingId: string | null;
} = { paused: false, screenCapturePaused: false, micUid: null, recordingOverride: false, continuingId: null };
let mockCapturedScenes: MeetingScreenScene[] = [];
const mockMics = [{ uid: "builtin", name: "MacBook Pro Microphone" }, { uid: "airpods", name: "AirPods Pro" }, { uid: "shure", name: "Shure MV7+" }];
const mockDisplays: DisplayOption[] = [
  { id: 1, name: "Built-in Retina Display", isPrimary: true },
  { id: 2, name: "Studio Display", isPrimary: false },
];

function mockMeetings(): MeetingsToday {
  const q = new URLSearchParams(location.search);
  const live = mockLive.recordingOverride ? "recording" : q.get("live");
  const activeMicUid = mockLive.micUid ?? "builtin";
  const micName = mockMics.find((m) => m.uid === activeMicUid)?.name ?? "MacBook Pro Microphone";
  return {
    calendarAccess: true,
    live: (() => {
      const resolvedAI = mockResolve("meetings");
      const continuingItem = mockLive.continuingId
        ? MOCK_SNAPSHOT.items.find((i) => i.id === mockLive.continuingId)
        : undefined;
      const raw = live === "recording"
        ? { phase: "recording" as const, title: continuingItem?.title ?? "Weekly with Nik — onboarding drop-off", appName: continuingItem?.appName ?? "Google Meet", startedAt: minutesFromNow(-12.1),
            status: mockLive.paused ? "Paused" : "Recording locally", micName, systemAudio: true, audioHealth: null,
            paused: mockLive.paused, activeSeconds: 726, clockStartedAt: minutesFromNow(-12.1), mics: mockMics, micUid: mockLive.micUid, activeMicUid,
            meetingId: mockLive.continuingId ?? "2", eventId: continuingItem ? null : "e2",
            notes: continuingItem?.notesPreview ?? "- Mic step is where people drop\n- Show the live level before the first dictation",
            screenContextEnabled: true, screenShareActive: true, screenCapturePaused: mockLive.screenCapturePaused, screenSharePresenter: "Sara Lindqvist",
            screenSceneCount: 1 + mockCapturedScenes.length }
        : live === "processing"
          ? { phase: "processing" as const, meetingId: "2", title: "Weekly with Nik — onboarding drop-off", appName: "Google Meet", startedAt: null, status: "Writing up",
              processing: [{ title: "Finishing transcript", state: "complete" as const }, { title: "Naming speakers", state: "active" as const }, { title: "Summary and actions", state: "pending" as const }] }
          : live === "detecting"
            ? { phase: "detecting" as const, title: "Weekly with Nik — onboarding drop-off", appName: "Google Meet", startedAt: null, canStartRoomMode: true, detectUrl: "https://meet.google.com/abc-defg-hij" }
            : live === "saved"
              ? (() => {
                  const folder = mockOrg.folders.find((f) => f.itemIDs.includes("2"));
                  return {
                    phase: "saved" as const,
                    title: "Pricing & onboarding call",
                    appName: "Zoom",
                    startedAt: null,
                    savedMeetingId: "2",
                    savedFolderId: folder?.id ?? null,
                    savedFolderName: folder?.name ?? null,
                    savedFiledReason: mockOrg.filedReason["2"] ?? null,
                    savedFilingDismissed: mockOrg.dismissedFiling.has("2"),
                    savedFolders: mockOrg.folders.map((f) => ({ id: f.id, name: f.name, count: f.itemIDs.length, builtIn: false, origin: f.origin, emoji: f.emoji ?? null })),
                    savedSuggestions: folder
                      ? []
                      : [{ kind: "newFolder" as const, folderID: null, name: "Speedinvest", reason: "People from speedinvest.com are in this meeting" }],
                    savedCompanyId: "co_dom_speedinvest.com",
                    savedCompanyName: "Speedinvest",
                    savedCompanyDomain: "speedinvest.com",
                    savedRuleCompanyHasOffer: !mockOrg.rules.some((r) => r.kind === "company" && r.value === "co_dom_speedinvest.com") && !mockOrg.dismissedRuleOffers.has("co_dom_speedinvest.com"),
                  };
                })()
              : null;
      return raw ? { ...raw, aiEngineId: resolvedAI.engineId, aiEngineLabel: resolvedAI.label } : null;
    })(),
    events: [
      { id: "e1", title: "Investor update — Q4", start: minutesFromNow(-300), end: minutesFromNow(-270), url: "https://zoom.us/j/123", attendees: 6 },
      { id: "e2", title: "Weekly with Nik — onboarding drop-off", start: minutesFromNow(live ? -12 : 6), end: minutesFromNow(live ? 18 : 36), url: "https://meet.google.com/abc-defg-hij", attendees: 4 },
      { id: "e3", title: "Design review — monochrome canvas", start: minutesFromNow(95), end: minutesFromNow(125), url: "https://teams.microsoft.com/l/meetup-join/1", attendees: 3 },
      { id: "e4", title: "Coffee with Sara", start: minutesFromNow(180), end: minutesFromNow(210), url: null, attendees: 1 },
    ].filter((ev) => !mockHiddenEventIds.has(ev.id)),
  };
}

// ── mock organization (mirrors WebUIBridge.organize; Swift is the source of truth) ──
const q = new URLSearchParams(location.search);
const PROJECT_TEMPLATES: ProjectTemplateSummary[] = [
  { id: "sales_calls", name: "Sales Calls", hint: "Calls with prospects and new companies", suggestedKeywords: ["demo", "pricing", "pilot", "proposal", "sales", "discovery"] },
  { id: "customers", name: "Existing Customers", hint: "Onboarding, check-ins and renewals", suggestedKeywords: ["onboarding", "renewal", "qbr", "support", "customer"] },
  { id: "hiring", name: "Hiring", hint: "Candidate screens and debriefs", suggestedKeywords: ["interview", "candidate", "debrief", "screen", "hiring"] },
  { id: "one_on_ones", name: "1:1s", hint: "Regular 1:1 check-ins", suggestedKeywords: ["1:1", "1-1", "one on one", "check-in"] },
  { id: "engineering", name: "Product & Eng", hint: "Design reviews, architecture and sprints", suggestedKeywords: ["standup", "sprint", "architecture", "design review", "retro"] },
  { id: "leadership", name: "Team & Strategy", hint: "Planning, OKRs and leadership syncs", suggestedKeywords: ["roadmap", "strategy", "okr", "all hands", "leadership"] },
];
interface MockPersonMergeRecord {
  aliasKeys: string[];
  emails: string[];
  displayName?: string;
}

const mockDeletedIds = new Set<string>();
const mockHiddenEventIds = new Set<string>();
const mockOrg: {
  folders: { id: string; name: string; itemIDs: string[]; origin: string; emoji?: string | null }[];
  tags: Record<string, string[]>;
  rules: FilingRuleDTO[];
  companyLinks: Record<string, { domains: string[]; members: string[]; excluded: string[]; hidden?: boolean; explicit?: boolean }>;
  selfEmails: string[];
  hiddenPeople: string[];
  dismissedFiling: Set<string>;
  dismissedRuleOffers: Set<string>;
  dismissedPersonLinks: Set<string>;
  personMerges: Map<string, MockPersonMergeRecord>;
  dismissedPersonMerges: Set<string>;
  filedReason: Record<string, string>;
  sidebarCollapsedSections: string[];
  sidebarHiddenShortcuts: string[];
} = q.has("organized")
  ? {
      folders: [
        { id: "leadership", name: "Team & Strategy", itemIDs: ["10"], origin: "template" },
        { id: "f-speed", name: "Speedinvest", itemIDs: ["2"], origin: "user", emoji: "💼" },
      ],
      tags: { "2": ["onboarding"], "9": ["investors", "q4"], "7": ["brand"] },
      rules: [],
      companyLinks: {},
      selfEmails: ["thomas@supercenter.app"],
      hiddenPeople: [],
      dismissedFiling: new Set(),
      dismissedRuleOffers: new Set(),
      dismissedPersonLinks: new Set(),
      personMerges: new Map(),
      dismissedPersonMerges: new Set(),
      filedReason: {},
      sidebarCollapsedSections: [],
      sidebarHiddenShortcuts: [],
    }
  : {
      folders: [],
      tags: {},
      rules: [],
      companyLinks: {},
      selfEmails: ["thomas@supercenter.app"],
      hiddenPeople: [],
      dismissedFiling: new Set(),
      dismissedRuleOffers: new Set(),
      dismissedPersonLinks: new Set(),
      personMerges: new Map(),
      dismissedPersonMerges: new Set(),
      filedReason: {},
      sidebarCollapsedSections: [],
      sidebarHiddenShortcuts: [],
    };
let mockCompanyGraphRevision = 0;
let mockRuleSeq = 0;
let mockPersonUndoSeq = 0;

interface MockPersonMergeUndo {
  primaryKey: string;
  prevPersonMerges: Map<string, MockPersonMergeRecord>;
  prevRules: FilingRuleDTO[];
  prevHiddenPeople: string[];
  prevSidebarHiddenPeople: string[];
  prevDismissedMerges: string[];
  prevVoiceprints: LearnedVoiceprintDTO[];
}
const mockPersonMergeUndos = new Map<string, MockPersonMergeUndo>();

interface MockPairSeed {
  left: string;
  right: string;
  similarity: number;
  lowerQuartile: number;
  zScore: number;
  margin: number;
  confidence: number;
  rule: string;
  reasons: string[];
}

const INITIAL_MOCK_VOICEPRINTS: LearnedVoiceprintDTO[] = [
  {
    personKey: "alex@acme.com",
    displayName: "Alex Chen",
    email: "alex@acme.com",
    aliasEmails: [],
    aliasKeys: [],
    speechSeconds: 142,
    sampleCount: 6,
    meetingCount: 1,
    lastUpdatedAt: yesterday(15, 10),
  },
  {
    personKey: "alex@newco.com",
    displayName: "Alex C.",
    email: "alex@newco.com",
    aliasEmails: [],
    aliasKeys: [],
    speechSeconds: 68,
    sampleCount: 3,
    meetingCount: 1,
    lastUpdatedAt: yesterday(14, 20),
  },
  {
    personKey: "alex.chen@gmail.com",
    displayName: "Alex Chen",
    email: "alex.chen@gmail.com",
    aliasEmails: [],
    aliasKeys: [],
    speechSeconds: 41,
    sampleCount: 2,
    meetingCount: 1,
    lastUpdatedAt: yesterday(10, 45),
  },
  {
    personKey: "nik@speedinvest.com",
    displayName: "Nik Weber",
    email: "nik@speedinvest.com",
    aliasEmails: [],
    aliasKeys: [],
    speechSeconds: 210,
    sampleCount: 8,
    meetingCount: 2,
    lastUpdatedAt: today(13, 58),
  },
  {
    personKey: "lena@oldendorff.com",
    displayName: "Lena Ortiz",
    email: "lena@oldendorff.com",
    aliasEmails: [],
    aliasKeys: [],
    speechSeconds: 118,
    sampleCount: 5,
    meetingCount: 2,
    lastUpdatedAt: today(9, 0),
  },
  {
    personKey: "paula@stripe.com",
    displayName: "Paula Chen",
    email: "paula@stripe.com",
    aliasEmails: [],
    aliasKeys: [],
    speechSeconds: 95,
    sampleCount: 4,
    meetingCount: 1,
    lastUpdatedAt: today(8, 30),
  },
];

const MOCK_NIK_AVATAR_SVG =
  "data:image/svg+xml;utf8," +
  encodeURIComponent(
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0%" stop-color="#27272a"/><stop offset="100%" stop-color="#52525b"/></linearGradient></defs><rect width="64" height="64" fill="url(#g)"/><circle cx="32" cy="24" r="11" fill="#f4f4f5"/><path d="M13 56c2-11 10-17 19-17s17 6 19 17z" fill="#e4e4e7"/></svg>',
  );

function mockPeopleAvatarsFor(rawParams: unknown): Record<string, string> {
  if (!rawParams || typeof rawParams !== "object") return {};
  const emailEntry = Object.entries(rawParams).find(([k]) => k === "emails");
  const emails = emailEntry ? mockStringListParam(emailEntry[1]) : [];
  const out: Record<string, string> = {};
  for (const raw of emails) {
    const clean = raw.trim().toLowerCase();
    if (clean === "nik@speedinvest.com") out[clean] = MOCK_NIK_AVATAR_SVG;
  }
  return out;
}

let mockVoiceprints: LearnedVoiceprintDTO[] = INITIAL_MOCK_VOICEPRINTS.map((vp) => ({
  ...vp,
  aliasEmails: [...vp.aliasEmails],
  aliasKeys: [...vp.aliasKeys],
}));

const MOCK_ALEX_PAIR_SEEDS: MockPairSeed[] = [
  {
    left: "alex@acme.com",
    right: "alex@newco.com",
    similarity: 0.89,
    lowerQuartile: 0.84,
    zScore: 3.1,
    margin: 1.9,
    confidence: 0.94,
    rule: "Voice + 1:1 + Name",
    reasons: ["Voice similarity 89%", "Same person across two domains", "Confirmed 1-on-1 segments"],
  },
  {
    left: "alex@acme.com",
    right: "alex.chen@gmail.com",
    similarity: 0.85,
    lowerQuartile: 0.81,
    zScore: 2.7,
    margin: 1.6,
    confidence: 0.90,
    rule: "Voice + Full Name",
    reasons: ["Voice similarity 85%", "Exact full name match (Alex Chen)"],
  },
  {
    left: "alex@newco.com",
    right: "alex.chen@gmail.com",
    similarity: 0.84,
    lowerQuartile: 0.79,
    zScore: 2.5,
    margin: 1.4,
    confidence: 0.87,
    rule: "Voice + Initial + Name",
    reasons: ["Voice similarity 84%", "Shared surname & initial match"],
  },
];

function mockMergePairKey(a: string, b: string): string {
  const na = a.trim().toLowerCase();
  const nb = b.trim().toLowerCase();
  return na < nb ? `${na}|${nb}` : `${nb}|${na}`;
}

function canonicalMockPersonKey(rawKey: string): string {
  const norm = rawKey.trim().toLowerCase();
  if (!norm) return "";
  if (mockOrg.personMerges.has(norm)) return norm;
  for (const [primary, rec] of mockOrg.personMerges.entries()) {
    const aliases = rec.aliasKeys.map((k) => k.trim().toLowerCase());
    const emails = rec.emails.map((e) => e.trim().toLowerCase());
    if (aliases.includes(norm) || emails.includes(norm)) return primary;
  }
  return norm;
}

function collectMockPersonEmails(key: string): string[] {
  const canon = canonicalMockPersonKey(key);
  const out: string[] = [];
  const pushEmail = (raw?: string | null) => {
    const norm = raw ? raw.trim().toLowerCase() : "";
    if (norm.includes("@") && !out.includes(norm)) out.push(norm);
  };
  pushEmail(canon);
  const rec = mockOrg.personMerges.get(canon);
  if (rec) {
    for (const e of rec.emails) pushEmail(e);
    for (const a of rec.aliasKeys) pushEmail(a);
  }
  return out;
}

function cloneMockPersonMerges(): Map<string, MockPersonMergeRecord> {
  const copy = new Map<string, MockPersonMergeRecord>();
  for (const [k, v] of mockOrg.personMerges.entries()) {
    copy.set(k, { aliasKeys: [...v.aliasKeys], emails: [...v.emails], displayName: v.displayName });
  }
  return copy;
}

function buildAlexSuggestion(activeAlexMembers: LearnedVoiceprintDTO[]): VoiceMergeSuggestionDTO | null {
  if (activeAlexMembers.length < 2) return null;
  const activeKeys = new Set(activeAlexMembers.map((m) => m.personKey.toLowerCase()));
  const validPairs: VoiceMergePairEvidenceDTO[] = MOCK_ALEX_PAIR_SEEDS
    .filter((seed) =>
      activeKeys.has(seed.left)
      && activeKeys.has(seed.right)
      && !mockOrg.dismissedPersonMerges.has(mockMergePairKey(seed.left, seed.right)))
    .map((seed) => ({
      leftKey: seed.left,
      rightKey: seed.right,
      similarity: seed.similarity,
      lowerQuartileSimilarity: seed.lowerQuartile,
      zScore: seed.zScore,
      margin: seed.margin,
      confidence: seed.confidence,
      rule: seed.rule,
      reasons: [...seed.reasons],
    }));

  const connectedKeys = new Set<string>();
  for (const p of validPairs) {
    connectedKeys.add(p.leftKey);
    connectedKeys.add(p.rightKey);
  }
  const clusterMembers = activeAlexMembers.filter((m) => connectedKeys.has(m.personKey.toLowerCase()));
  if (clusterMembers.length < 2) return null;

  const sortedVps = [...clusterMembers].sort(
    (a, b) => b.sampleCount - a.sampleCount || b.speechSeconds - a.speechSeconds,
  );
  const primaryVp = sortedVps.at(0);
  if (!primaryVp) return null;

  const primaryKey = primaryVp.personKey.toLowerCase();
  const members: VoiceMergeMemberDTO[] = sortedVps.map((vp) => {
    const key = vp.personKey.toLowerCase();
    const isPrimary = key === primaryKey;
    const pairToPrimary = isPrimary
      ? undefined
      : validPairs.find((p) =>
          (p.leftKey === primaryKey && p.rightKey === key) || (p.rightKey === primaryKey && p.leftKey === key));
    return {
      key: vp.personKey,
      displayName: vp.displayName,
      email: vp.email,
      hasVoiceprint: true,
      speechSeconds: vp.speechSeconds,
      meetingCount: vp.meetingCount,
      isPrimaryRecommended: isPrimary,
      similarityToPrimary: isPrimary ? null : (pairToPrimary ? pairToPrimary.similarity : 0.84),
      aliasEmails: [...vp.aliasEmails],
      sampleCount: vp.sampleCount,
    };
  });
  const sims = validPairs.map((p) => p.similarity).filter((v): v is number => v != null);
  const avgSim = sims.length > 0 ? Number((sims.reduce((acc, v) => acc + v, 0) / sims.length).toFixed(2)) : null;
  return {
    id: members.map((m) => m.key).sort().join("|"),
    recommendedPrimaryKey: primaryVp.personKey,
    confidence: validPairs.reduce((acc, p) => Math.max(acc, p.confidence), 0.87),
    confidenceTier: "high",
    acousticSimilarity: avgSim,
    reasons: [
      `Voice match across ${members.length} profiles`,
      "Full name match (Alex Chen)",
      "1-on-1 meeting evidence",
    ],
    members,
    pairwise: validPairs,
  };
}

function buildMockVoiceMergeOverview(): VoiceMergeOverviewDTO {
  const vpByKey = new Map(mockVoiceprints.map((v) => [v.personKey.toLowerCase(), v]));
  const activeAlexMembers: LearnedVoiceprintDTO[] = [];
  for (const k of ["alex@acme.com", "alex@newco.com", "alex.chen@gmail.com"]) {
    const vp = vpByKey.get(k);
    if (vp && canonicalMockPersonKey(k) === k) activeAlexMembers.push(vp);
  }
  const alexSuggestion = buildAlexSuggestion(activeAlexMembers);
  return {
    suggestions: alexSuggestion ? [alexSuggestion] : [],
    voiceprints: mockVoiceprints.map((vp) => ({
      ...vp,
      aliasEmails: [...vp.aliasEmails],
      aliasKeys: [...vp.aliasKeys],
    })),
    contactsAuthorized: true,
  };
}
let mockSidebarOrder: SidebarOrder = normalizeSidebarOrder(DEFAULT_SIDEBAR_ORDER);
const PERSONAL = new Set(["gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com", "icloud.com", "me.com", "proton.me", "protonmail.com", "yahoo.com", "hey.com", "fastmail.com"]);
const domainOf = (e: string | null) => (e && e.includes("@") ? e.split("@")[1].toLowerCase() : null);
const companyNameForDomain = (d: string) => d.split(".").slice(-2, -1)[0].replace(/(^|-)(\w)/g, (_m, sep, c) => (sep ? " " : "") + c.toUpperCase());
const mockAutoFiled = new Set<string>();
function resolveMockPersonState(email: string): {
  emailDom: string | null;
  isGeneric: boolean;
  priorExplicitId: string | null;
  priorDomOwnerId: string | null;
  wasExcluded: boolean;
  effectivePriorId: string | null;
} {
  const norm = email.trim().toLowerCase();
  const emailDom = domainOf(norm);
  const isGeneric = !emailDom || PERSONAL.has(emailDom);
  const priorExplicitEntry = norm
    ? Object.entries(mockOrg.companyLinks).find(([, rec]) => rec.members.includes(norm))
    : undefined;
  const priorExplicitId = priorExplicitEntry?.[0] ?? null;
  const priorDomOwnerEntry = emailDom
    ? Object.entries(mockOrg.companyLinks).find(([, rec]) => rec.domains.includes(emailDom))
    : undefined;
  const priorDomOwnerId = priorDomOwnerEntry?.[0] ?? null;
  const wasExcluded = Boolean(norm && priorDomOwnerEntry?.[1].excluded.includes(norm));
  let effectivePriorId: string | null;
  if (priorExplicitEntry) {
    effectivePriorId = priorExplicitEntry[1].hidden ? null : priorExplicitEntry[0];
  } else if (wasExcluded) {
    effectivePriorId = null;
  } else if (priorDomOwnerEntry) {
    effectivePriorId = priorDomOwnerEntry[1].hidden ? null : priorDomOwnerEntry[0];
  } else if (!isGeneric && emailDom) {
    effectivePriorId = `co_dom_${emailDom}`;
  } else {
    effectivePriorId = null;
  }
  return { emailDom, isGeneric, priorExplicitId, priorDomOwnerId, wasExcluded, effectivePriorId };
}
function resolveMockCompany(email: string | null, own: Set<string>): { id: string; name: string; domain: string; viaLink: boolean } | null {
  const norm = email?.trim().toLowerCase() ?? "";
  if (norm) {
    if (mockOrg.selfEmails.includes(norm)) return null;
    for (const [cid, rec] of Object.entries(mockOrg.companyLinks)) {
      if (rec.members.includes(norm)) {
        if (rec.hidden) return null;
        const prim = rec.domains[0] ?? "";
        return { id: cid, name: companyNameForDomain(prim || cid.replace(/^co_dom_/, "")), domain: prim, viaLink: !rec.domains.includes(domainOf(norm) ?? "") };
      }
    }
  }
  const d = domainOf(norm);
  if (!d) return null;
  for (const [cid, rec] of Object.entries(mockOrg.companyLinks)) {
    if (rec.domains.includes(d)) {
      if (norm && rec.excluded.includes(norm)) return null;
      if (rec.hidden) return null;
      const prim = rec.domains[0] ?? d;
      return { id: cid, name: companyNameForDomain(prim), domain: prim, viaLink: false };
    }
  }
  if (PERSONAL.has(d) || own.has(d)) return null;
  return { id: `co_dom_${d}`, name: companyNameForDomain(d), domain: d, viaLink: false };
}
function bareMockCompanyKey(key: string): string {
  const lower = key.trim().toLowerCase();
  return lower.startsWith("co_dom_") ? lower.slice("co_dom_".length) : lower;
}

function mockPersonRuleKey(p: { name?: string | null; email?: string | null }): string {
  const email = p.email?.trim().toLowerCase();
  if (email) return canonicalMockPersonKey(email);
  const name = p.name?.trim().toLowerCase();
  return name ? canonicalMockPersonKey(name) : "";
}

function mockCompanyRuleKeys(raw: string): Set<string> {
  const keys = new Set<string>();
  const norm = raw.trim().toLowerCase();
  if (!norm) return keys;
  keys.add(norm);
  const bare = bareMockCompanyKey(norm);
  if (bare && (norm.startsWith("co_dom_") || (bare.includes(".") && !norm.startsWith("co_")))) {
    keys.add(bare);
    keys.add(`co_dom_${bare}`);
  }
  const knownKey = findMockCompanyKey(norm);
  if (knownKey) {
    keys.add(knownKey.toLowerCase());
    for (const dom of mockOrg.companyLinks[knownKey]?.domains ?? []) {
      const dl = dom.trim().toLowerCase();
      if (!dl) continue;
      keys.add(dl);
      keys.add(`co_dom_${dl}`);
    }
  }
  return keys;
}

function mockRuleMatchesEntity(r: FilingRuleDTO, kind: FilingRuleDTO["kind"], normValue: string): boolean {
  if (r.kind !== kind) return false;
  if (r.value.toLowerCase() === normValue.toLowerCase()) return true;
  if (kind !== "company") return false;
  const rhs = mockCompanyRuleKeys(normValue);
  for (const key of mockCompanyRuleKeys(r.value)) {
    if (rhs.has(key)) return true;
  }
  return false;
}

function findMockCompanyKey(rawId: string): string | undefined {
  const key = rawId.trim().toLowerCase();
  if (!key) return undefined;
  const keys = Object.keys(mockOrg.companyLinks);
  const exact = keys.find((k) => k.toLowerCase() === key);
  if (exact) return exact;
  const directDom = keys.find((k) => mockOrg.companyLinks[k]!.domains.some((d) => d.toLowerCase() === key));
  if (directDom) return directDom;
  let extracted: string | null = null;
  if (key.startsWith("co_dom_")) {
    const bare = key.slice(7);
    extracted = bare || null;
  } else if (key.includes(".") && !key.startsWith("co_")) {
    extracted = key;
  }
  if (extracted) {
    return (
      keys.find((k) => !mockOrg.companyLinks[k]!.hidden && mockOrg.companyLinks[k]!.domains.includes(extracted!)) ??
      keys.find((k) => mockOrg.companyLinks[k]!.domains.includes(extracted!))
    );
  }
  return undefined;
}

function canonicalMockCompanyId(rawId: string): string {
  const existing = findMockCompanyKey(rawId);
  if (existing) return existing;
  const trimmed = rawId.trim();
  const lower = trimmed.toLowerCase();
  if (!lower) return "";
  if (lower.startsWith("co_dom_")) {
    const bare = lower.slice(7);
    return bare ? `co_dom_${bare}` : trimmed;
  }
  if (lower.includes(".") && !lower.startsWith("co_")) {
    return `co_dom_${lower}`;
  }
  return trimmed;
}

function migrateMockSidebarCompanyKey(oldId: string, removedDomain: string, nextId: string): void {
  if (!nextId || nextId === oldId) return;
  const targets = new Set<string>([oldId.toLowerCase(), removedDomain.toLowerCase()].filter(Boolean));
  if (oldId.toLowerCase().startsWith("co_dom_")) {
    const bare = oldId.slice(7).toLowerCase();
    if (bare) targets.add(bare);
  }
  const rewrite = (list: string[]): string[] => {
    const seen = new Set<string>();
    const out: string[] = [];
    for (const raw of list) {
      const trimmed = raw.trim();
      if (!trimmed) continue;
      const candidate = targets.has(trimmed.toLowerCase()) ? nextId : trimmed;
      const norm = candidate.toLowerCase();
      if (!seen.has(norm)) {
        seen.add(norm);
        out.push(candidate);
      }
    }
    return out;
  };
  mockSidebarOrder = {
    ...mockSidebarOrder,
    customOrder: {
      ...mockSidebarOrder.customOrder,
      companies: rewrite(mockSidebarOrder.customOrder.companies),
    },
    hidden: {
      companies: rewrite(mockSidebarOrder.hidden?.companies ?? []),
      people: [...(mockSidebarOrder.hidden?.people ?? [])],
    },
  };
}

function matchesSidebarHiddenCompany(
  company: { id?: string; domain: string; domains?: string[] },
  hiddenKeys: ReadonlySet<string>,
): boolean {
  if (hiddenKeys.size === 0) return false;
  const candidates = new Set<string>();
  const addKey = (raw?: string) => {
    const trimmed = raw?.trim().toLowerCase();
    if (!trimmed) return;
    candidates.add(trimmed);
    const bare = bareMockCompanyKey(trimmed);
    if (bare) {
      candidates.add(bare);
      candidates.add(`co_dom_${bare}`);
    }
  };
  addKey(company.id);
  addKey(company.domain);
  for (const dom of company.domains ?? []) addKey(dom);
  for (const cand of candidates) {
    if (hiddenKeys.has(cand)) return true;
  }
  return false;
}

interface MockPersonAcc {
  key: string;
  name: string;
  email: string | null;
  domain: string | null;
  emails: string[];
  aliasKeys: Set<string>;
  meetingIds: Set<string>;
  lastAt: string;
}

function indexMockSuggestions(suggestions: VoiceMergeSuggestionDTO[]): Map<string, VoiceMergeSuggestionDTO> {
  const byKey = new Map<string, VoiceMergeSuggestionDTO>();
  const addKey = (raw: string | null | undefined, suggestion: VoiceMergeSuggestionDTO) => {
    const k = raw ? raw.toLowerCase() : "";
    if (k && !byKey.has(k)) byKey.set(k, suggestion);
  };
  for (const s of suggestions) {
    addKey(s.recommendedPrimaryKey, s);
    for (const m of s.members) {
      addKey(m.key, s);
      addKey(m.email, s);
    }
  }
  return byKey;
}

function findPersonSuggestion(acc: MockPersonAcc, byKey: Map<string, VoiceMergeSuggestionDTO>): VoiceMergeSuggestionDTO | null {
  const direct = byKey.get(acc.key);
  if (direct) return direct;
  for (const alias of acc.aliasKeys) {
    const hit = byKey.get(alias);
    if (hit) return hit;
  }
  for (const em of acc.emails) {
    const hit = byKey.get(em);
    if (hit) return hit;
  }
  return null;
}

function normalizeMockEmail(raw: string | null | undefined): string {
  return raw ? raw.trim().toLowerCase() : "";
}

function isMockSelfIdentity(norm: string, canonical: string): boolean {
  return mockOrg.selfEmails.includes(norm) || mockOrg.selfEmails.some((s) => canonicalMockPersonKey(s) === canonical);
}

function updateMockPersonAcc(existing: MockPersonAcc, norm: string, canonical: string, itemId: string, itemDate: string): void {
  if (!existing.emails.includes(norm)) existing.emails.push(norm);
  if (norm !== canonical) existing.aliasKeys.add(norm);
  existing.meetingIds.add(itemId);
  if (itemDate > existing.lastAt) existing.lastAt = itemDate;
}

function createMockPersonAcc(
  norm: string,
  canonical: string,
  displayName: string | null,
  rawEmail: string | null,
  item: { id: string; date: string },
): MockPersonAcc {
  const rec = mockOrg.personMerges.get(canonical);
  const emails = collectMockPersonEmails(canonical);
  if (!emails.includes(norm)) emails.push(norm);
  const aliasKeys = new Set<string>(rec ? rec.aliasKeys.map((a) => a.toLowerCase()) : []);
  if (norm !== canonical) aliasKeys.add(norm);
  const preferredName = rec?.displayName ? rec.displayName.trim() : "";
  const primaryEmail = emails.at(0) ?? rawEmail;
  return {
    key: canonical,
    name: preferredName || displayName || canonical,
    email: primaryEmail,
    domain: domainOf(canonical) ?? domainOf(primaryEmail),
    emails,
    aliasKeys,
    meetingIds: new Set([item.id]),
    lastAt: item.date,
  };
}

function addParticipantToMockPeople(
  peopleAcc: Map<string, MockPersonAcc>,
  participant: { name: string | null; email: string | null },
  item: { id: string; date: string },
  hiddenPeopleSet: Set<string>,
): void {
  const norm = normalizeMockEmail(participant.email);
  if (!norm) return;
  const canonical = canonicalMockPersonKey(norm);
  if (isMockSelfIdentity(norm, canonical) || hiddenPeopleSet.has(canonical)) return;

  const existing = peopleAcc.get(canonical);
  if (existing) {
    updateMockPersonAcc(existing, norm, canonical, item.id, item.date);
    return;
  }
  peopleAcc.set(canonical, createMockPersonAcc(norm, canonical, participant.name, participant.email, item));
}

function buildMockPersonSummary(
  acc: MockPersonAcc,
  own: Set<string>,
  suggestionByKey: Map<string, VoiceMergeSuggestionDTO>,
): PersonSummary {
  const co = resolveMockCompany(acc.email, own);
  return {
    key: acc.key,
    name: acc.name,
    email: acc.email,
    domain: acc.domain,
    emails: acc.emails,
    aliasKeys: [...acc.aliasKeys].sort(),
    companyId: co ? co.id : null,
    companyName: co ? co.name : null,
    viaLink: co ? co.viaLink : false,
    count: acc.meetingIds.size,
    lastAt: acc.lastAt,
    mergeSuggestion: findPersonSuggestion(acc, suggestionByKey),
  };
}

function collectMockPeople(
  items: { id: string; date: string; people?: { name: string | null; email: string | null }[] }[],
  own: Set<string>,
  suggestionByKey: Map<string, VoiceMergeSuggestionDTO>,
): Map<string, PersonSummary> {
  const hiddenPeopleSet = new Set(mockOrg.hiddenPeople.map((k) => canonicalMockPersonKey(k)));
  const peopleAcc = new Map<string, MockPersonAcc>();
  for (const it of items) {
    if (!it.people) continue;
    for (const p of it.people) addParticipantToMockPeople(peopleAcc, p, it, hiddenPeopleSet);
  }
  const people = new Map<string, PersonSummary>();
  for (const acc of peopleAcc.values()) people.set(acc.key, buildMockPersonSummary(acc, own, suggestionByKey));
  return people;
}

function resolveMemberName(
  mergedInfo: PersonSummary | undefined,
  participantName: string | null,
  norm: string,
): string {
  if (mergedInfo && mergedInfo.name) return mergedInfo.name;
  const trimmed = participantName ? participantName.trim() : "";
  if (trimmed) return trimmed;
  return norm.split("@").at(0) || norm;
}

function isVisibleMockParticipant(rawNorm: string, cid: string, own: Set<string>, seenInMeeting: Set<string>): { norm: string; viaLink: boolean } | null {
  if (!rawNorm) return null;
  const norm = canonicalMockPersonKey(rawNorm);
  if (!norm || mockOrg.selfEmails.includes(norm) || mockOrg.hiddenPeople.includes(norm)) return null;
  const resolved = resolveMockCompany(rawNorm, own);
  if (!resolved || resolved.id !== cid || seenInMeeting.has(norm)) return null;
  return { norm, viaLink: resolved.viaLink };
}

function addMockCompanyParticipant(
  membersByKey: Map<string, CompanyMemberSummary>,
  seenInMeeting: Set<string>,
  participant: { name: string | null; email: string | null },
  cid: string,
  own: Set<string>,
  people: Map<string, PersonSummary>,
): void {
  const checked = isVisibleMockParticipant(normalizeMockEmail(participant.email), cid, own, seenInMeeting);
  if (!checked) return;
  seenInMeeting.add(checked.norm);

  const existing = membersByKey.get(checked.norm);
  const mergedInfo = people.get(checked.norm);
  const name = resolveMemberName(mergedInfo, participant.name, checked.norm);
  if (existing) {
    existing.count += 1;
    if (!existing.name && name) existing.name = name;
    return;
  }
  membersByKey.set(checked.norm, {
    key: checked.norm,
    name,
    email: mergedInfo ? mergedInfo.email : participant.email,
    domain: domainOf(checked.norm),
    viaLink: checked.viaLink,
    count: 1,
  });
}

function mockOrganize(): HomeSnapshot {
  const own = new Set(mockOrg.selfEmails.map((e) => domainOf(e)).filter((d): d is string => !!d && !PERSONAL.has(d)));
  const sidebarHiddenPeople = new Set((mockSidebarOrder.hidden?.people ?? []).map((k) => k.trim().toLowerCase()).filter(Boolean));
  const sidebarHiddenCompanies = new Set((mockSidebarOrder.hidden?.companies ?? []).map((k) => k.trim().toLowerCase()).filter(Boolean));
  const items = MOCK_SNAPSHOT.items
    .filter((it) => !mockDeletedIds.has(it.id))
    .map((it) => {
      const folderIds = mockOrg.folders.filter((f) => f.itemIDs.includes(it.id)).map((f) => f.id);
      const companyIds = [...new Set((it.people ?? []).map((p) => resolveMockCompany(p.email, own)?.id).filter((id): id is string => !!id))];
      return {
        ...it,
        folderIds,
        companyIds,
        tags: mockOrg.tags[it.id] ?? [],
        suggestions: [] as Suggestion[],
        filedReason: folderIds.length ? (mockOrg.filedReason[it.id] ?? null) : null,
      };
    });
  const liveFolderIds = new Set(mockOrg.folders.map((x) => x.id));
  const liveRules = mockOrg.rules.filter((r) => liveFolderIds.has(r.folderId));
  const personRules = liveRules.filter((r) => r.kind === "person");
  const companyRules = liveRules.filter((r) => r.kind === "company");
  const titleRules = liveRules.filter((r) => r.kind === "titleContains");
  for (const it of items) {
    if (it.kind !== "meeting" || it.folderIds.length || mockAutoFiled.has(it.id)) continue;
    let rule = personRules.find((r) =>
      (it.people ?? []).some((p) => {
        const key = mockPersonRuleKey(p);
        return !!key && key === r.value.trim().toLowerCase();
      }),
    );
    if (!rule && companyRules.length > 0) {
      const identifiers = new Set<string>();
      for (const cid of it.companyIds ?? []) {
        for (const k of mockCompanyRuleKeys(cid)) identifiers.add(k);
      }
      rule = companyRules.find((r) => {
        for (const k of mockCompanyRuleKeys(r.value)) {
          if (identifiers.has(k)) return true;
        }
        return false;
      });
    }
    if (!rule && titleRules.length > 0) {
      rule = titleRules.find((r) => {
        const needle = r.value.trim().toLowerCase();
        return !!needle && it.title.toLowerCase().includes(needle);
      });
    }
    const f = rule ? mockOrg.folders.find((x) => x.id === rule.folderId) : undefined;
    if (f) {
      f.itemIDs.push(it.id);
      it.folderIds = [f.id];
      it.filedReason = "rule";
      mockOrg.filedReason[it.id] = "rule";
      mockAutoFiled.add(it.id);
    }
  }
  for (const it of items) {
    if (it.kind !== "meeting" || it.folderIds.length || mockOrg.dismissedFiling.has(it.id)) continue;
    const mine = new Set(it.companyIds ?? []);
    const hits = mockOrg.folders.filter((f) => !f.itemIDs.includes(it.id)).map((f) => {
      const shared = f.itemIDs.filter((id) => (items.find((x) => x.id === id)?.companyIds ?? []).some((cid) => mine.has(cid)));
      return { f, n: shared.length };
    }).filter((h) => h.n > 0).sort((a, b) => b.n - a.n);
    // Only existing projects, like Swift: Companies already groups a company with no project.
    if (hits.length) it.suggestions = hits.slice(0, 2).map((h) => ({ kind: "folder", folderID: h.f.id, name: h.f.name, reason: `${h.n === 1 ? "1 meeting" : h.n + " meetings"} match this project` }));
  }
  const mergeOverview = buildMockVoiceMergeOverview();
  const suggestionByKey = indexMockSuggestions(mergeOverview.suggestions);
  const people = collectMockPeople(items, own, suggestionByKey);
  const companies = new Map<string, Omit<CompanySummary, "members"> & { membersByKey: Map<string, CompanyMemberSummary> }>();
  for (const it of items) {
    if (it.kind !== "meeting") continue;
    for (const cid of it.companyIds ?? []) {
      const co = (it.people ?? []).map((p) => resolveMockCompany(p.email, own)).find((c) => c?.id === cid);
      if (!co) continue;
      const rec = mockOrg.companyLinks[cid];
      const domains = rec?.domains.length ? rec.domains : (co.domain ? [co.domain] : []);
      const cur = companies.get(cid) ?? { id: cid, domain: co.domain, domains, name: co.name, count: 0, people: 0, lastAt: it.date, membersByKey: new Map<string, CompanyMemberSummary>() };
      cur.count += 1;
      const seenInMeeting = new Set<string>();
      for (const p of it.people ?? []) {
        addMockCompanyParticipant(cur.membersByKey, seenInMeeting, p, cid, own, people);
      }
      if (it.date > cur.lastAt) cur.lastAt = it.date;
      companies.set(cid, cur);
    }
  }
  for (const [cid, rec] of Object.entries(mockOrg.companyLinks)) {
    if (rec.hidden) continue;
    let cur = companies.get(cid);
    if (!cur) {
      if (!rec.explicit) continue;
      const primaryDomain = rec.domains[0] ?? "";
      cur = {
        id: cid,
        domain: primaryDomain,
        domains: [...rec.domains],
        name: companyNameForDomain(primaryDomain || cid.replace(/^co_dom_/, "")),
        count: 0,
        people: 0,
        lastAt: "",
        membersByKey: new Map<string, CompanyMemberSummary>(),
      };
      companies.set(cid, cur);
    }
    for (const rawMember of rec.members) {
      const norm = rawMember.trim().toLowerCase();
      if (!norm || mockOrg.selfEmails.includes(norm) || mockOrg.hiddenPeople.includes(norm) || cur.membersByKey.has(norm)) continue;
      const dom = domainOf(norm);
      cur.membersByKey.set(norm, {
        key: norm,
        name: norm.split("@")[0] ?? norm,
        email: norm,
        domain: dom,
        viaLink: dom ? !rec.domains.includes(dom) : true,
        count: 0,
      });
    }
  }
  const itemDateById = new Map(items.map((it) => [it.id, it.date]));
  const tagCounts = new Map<string, number>();
  const tagLastAt = new Map<string, string>();
  Object.entries(mockOrg.tags).forEach(([id, ts]) => {
    if (mockDeletedIds.has(id)) return;
    const d = itemDateById.get(id);
    ts.forEach((t) => {
      tagCounts.set(t, (tagCounts.get(t) ?? 0) + 1);
      if (d && (!tagLastAt.has(t) || d > tagLastAt.get(t)!)) tagLastAt.set(t, d);
    });
  });
  const rawCompanies: CompanySummary[] = [...companies.values()].map(({ membersByKey, ...c }) => {
    const members = [...membersByKey.values()].sort(
      (a, b) => b.count - a.count || a.name.localeCompare(b.name) || a.key.localeCompare(b.key)
    );
    return { ...c, people: members.length, members };
  });
  const selfEmailSet = new Set(mockOrg.selfEmails.map((e) => e.toLowerCase()));
  const rawFolders = mockOrg.folders.map((f) => {
    const agg = getProjectMeetings({
      folderId: f.id,
      items,
      rules: liveRules,
      companies: rawCompanies,
      selfEmails: selfEmailSet,
    });
    let lastAt: string | null = null;
    for (const it of agg) {
      if (!lastAt || it.date > lastAt) lastAt = it.date;
    }
    return { id: f.id, name: f.name, count: agg.length, builtIn: false, origin: f.origin, emoji: f.emoji ?? null, lastAt };
  });
  const rawTags = [...tagCounts].map(([name, count]) => ({ name, count, lastAt: tagLastAt.get(name) ?? null }));
  const companyCustomOrder = mockSidebarOrder.customOrder.companies.map((raw) => {
    const bare = raw.startsWith("co_dom_") ? raw.slice(7).toLowerCase() : raw.toLowerCase();
    const hit = rawCompanies.find((c) => c.id === raw || c.domain.toLowerCase() === bare || (c.domains ?? []).some((d) => d.toLowerCase() === bare));
    return hit ? (hit.id || hit.domain) : raw;
  });
  return {
    ...MOCK_SNAPSHOT, items,
    ...(welcomeDemo ? { counts: { dictation: 3, meeting: 1, memo: 0, command: 0 } } : {}),
    folders: sortSidebarItems(rawFolders, { mode: mockSidebarOrder.sort.folders, customOrder: mockSidebarOrder.customOrder.folders, key: (f) => f.id, name: (f) => f.name, count: (f) => f.count, lastAt: (f) => f.lastAt }),
    templates: PROJECT_TEMPLATES,
    rules: mockOrg.rules,
    selfEmails: mockOrg.selfEmails,
    ownDomains: [...own],
    sidebarCollapsedSections: mockOrg.sidebarCollapsedSections,
    sidebarHiddenShortcuts: mockOrg.sidebarHiddenShortcuts,
    people: sortSidebarItems([...people.values()].filter((x) => !sidebarHiddenPeople.has(x.key.toLowerCase())), { mode: mockSidebarOrder.sort.people, customOrder: mockSidebarOrder.customOrder.people, limit: 500, key: (p) => p.key, name: (p) => p.name, count: (p) => p.count, lastAt: (p) => p.lastAt }),
    hiddenPeople: [...people.values()].filter((x) => sidebarHiddenPeople.has(x.key.toLowerCase())),
    hiddenCompanies: rawCompanies.filter((c) => matchesSidebarHiddenCompany(c, sidebarHiddenCompanies)),
    companies: sortSidebarItems(rawCompanies.filter((c) => !matchesSidebarHiddenCompany(c, sidebarHiddenCompanies)), { mode: mockSidebarOrder.sort.companies, customOrder: companyCustomOrder, key: (c) => c.id || c.domain, name: (c) => c.name, count: (c) => c.count, lastAt: (c) => c.lastAt }),
    tags: sortSidebarItems(rawTags, { mode: mockSidebarOrder.sort.tags, customOrder: mockSidebarOrder.customOrder.tags, key: (t) => t.name, name: (t) => t.name, count: (t) => t.count, lastAt: (t) => t.lastAt }),
    sidebarOrder: normalizeSidebarOrder(mockSidebarOrder),
  };
}
function mockStringParam(val: unknown): string {
  return typeof val === "string" ? val.trim() : "";
}

function mockStringListParam(val: unknown): string[] {
  if (!Array.isArray(val)) return [];
  const out: string[] = [];
  for (const item of val) {
    if (typeof item !== "string") continue;
    const norm = item.trim().toLowerCase();
    if (norm) out.push(norm);
  }
  return out;
}

function mergeMockVoiceprints(
  primaryKey: string,
  consumedSet: Set<string>,
  displayName: string | undefined,
): void {
  const primaryVp = mockVoiceprints.find((v) => v.personKey.toLowerCase() === primaryKey);
  const consumedVps = mockVoiceprints.filter((v) => consumedSet.has(v.personKey.toLowerCase()));
  if (!primaryVp || consumedVps.length === 0) return;

  const nextEmails = [...primaryVp.aliasEmails];
  const nextKeys = [...primaryVp.aliasKeys];
  let addSeconds = 0;
  let addSamples = 0;
  let addMeetings = 0;
  const pushEmail = (em: string | null) => {
    if (em && em !== primaryVp.email && !nextEmails.includes(em)) nextEmails.push(em);
  };
  for (const vp of consumedVps) {
    addSeconds += vp.speechSeconds;
    addSamples += vp.sampleCount;
    addMeetings += vp.meetingCount;
    pushEmail(vp.email);
    for (const ae of vp.aliasEmails) pushEmail(ae);
    if (!nextKeys.includes(vp.personKey)) nextKeys.push(vp.personKey);
    for (const ak of vp.aliasKeys) if (!nextKeys.includes(ak)) nextKeys.push(ak);
  }
  mockVoiceprints = mockVoiceprints
    .filter((v) => !consumedSet.has(v.personKey.toLowerCase()))
    .map((v) => v.personKey.toLowerCase() === primaryKey
      ? {
          ...v,
          displayName: displayName || v.displayName,
          aliasEmails: nextEmails,
          aliasKeys: nextKeys,
          speechSeconds: v.speechSeconds + addSeconds,
          sampleCount: v.sampleCount + addSamples,
          meetingCount: v.meetingCount + addMeetings,
        }
      : v);
}

function appendUniqueStrings(target: string[], additions: string[], exclude?: string): void {
  for (const item of additions) {
    if (item !== exclude && !target.includes(item)) target.push(item);
  }
}

function absorbMockPersonSources(
  primaryKey: string,
  uniqueSources: string[],
  rawDisplayName: string | undefined,
): { mergedKeys: string[]; consumedKeys: string[]; record: MockPersonMergeRecord } {
  const existingPrimary: MockPersonMergeRecord = mockOrg.personMerges.get(primaryKey) ?? {
    aliasKeys: [],
    emails: primaryKey.includes("@") ? [primaryKey] : [],
    displayName: undefined,
  };
  const mergedKeys: string[] = [];
  const consumedKeys: string[] = [];
  for (const src of uniqueSources) {
    const srcRec = mockOrg.personMerges.get(src);
    const srcEmails = srcRec ? srcRec.emails : (src.includes("@") ? [src] : []);
    const allSrcKeys = srcRec ? [src, ...srcRec.aliasKeys] : [src];
    appendUniqueStrings(existingPrimary.aliasKeys, allSrcKeys, primaryKey);
    appendUniqueStrings(existingPrimary.emails, srcEmails);
    mockOrg.personMerges.delete(src);
    mergedKeys.push(src);
    consumedKeys.push(src);
  }
  if (rawDisplayName) existingPrimary.displayName = rawDisplayName;
  mockOrg.personMerges.set(primaryKey, existingPrimary);
  return { mergedKeys, consumedKeys, record: existingPrimary };
}

function migrateMockPersonRulesAndVisibility(primaryKey: string, consumedSet: Set<string>): void {
  mockOrg.rules = mockOrg.rules.map((r) =>
    r.kind === "person" && consumedSet.has(r.value.trim().toLowerCase()) ? { ...r, value: primaryKey } : r);
  if (mockOrg.hiddenPeople.includes(primaryKey)) return;
  mockOrg.hiddenPeople = mockOrg.hiddenPeople.filter((k) => !consumedSet.has(canonicalMockPersonKey(k)));
  const prevHidden = mockSidebarOrder.hidden;
  mockSidebarOrder = {
    ...mockSidebarOrder,
    hidden: {
      companies: prevHidden ? [...prevHidden.companies] : [],
      people: prevHidden ? prevHidden.people.filter((k) => !consumedSet.has(canonicalMockPersonKey(k))) : [],
    },
  };
}

function updateMockDismissedAfterMerge(
  primaryKey: string,
  mergedKeys: string[],
  record: MockPersonMergeRecord,
  rejectedKeys: string[],
): void {
  const mergedGroup = new Set([
    primaryKey,
    ...record.aliasKeys.map((k) => k.toLowerCase()),
    ...record.emails.map((e) => e.toLowerCase()),
  ]);
  const toDelete: string[] = [];
  for (const pair of mockOrg.dismissedPersonMerges) {
    const [a, b] = pair.split("|");
    if (a && b && mergedGroup.has(a) && mergedGroup.has(b)) toDelete.push(pair);
  }
  for (const pair of toDelete) mockOrg.dismissedPersonMerges.delete(pair);
  for (const rk of rejectedKeys) {
    mockOrg.dismissedPersonMerges.add(mockMergePairKey(primaryKey, rk));
    for (const src of mergedKeys) mockOrg.dismissedPersonMerges.add(mockMergePairKey(src, rk));
  }
}

function captureMockPersonUndo(primaryKey: string): Omit<MockPersonMergeUndo, "primaryKey"> & { primaryKey: string } {
  const prevHidden = mockSidebarOrder.hidden;
  return {
    primaryKey,
    prevPersonMerges: cloneMockPersonMerges(),
    prevRules: mockOrg.rules.map((r) => ({ ...r })),
    prevHiddenPeople: [...mockOrg.hiddenPeople],
    prevSidebarHiddenPeople: prevHidden ? [...prevHidden.people] : [],
    prevDismissedMerges: [...mockOrg.dismissedPersonMerges],
    prevVoiceprints: mockVoiceprints.map((vp) => ({ ...vp, aliasEmails: [...vp.aliasEmails], aliasKeys: [...vp.aliasKeys] })),
  };
}

function applyMockMergePeople(p: Record<string, unknown>): MergePeopleResult | { ok: false } {
  const rawPrimary = mockStringParam(p.primaryKey).toLowerCase();
  const rawSources = mockStringListParam(p.sourceKeys);
  const rawDisplayName = mockStringParam(p.displayName) || undefined;
  const rejectedKeys = mockStringListParam(p.rejectedKeys);
  const primaryKey = canonicalMockPersonKey(rawPrimary);
  if (!primaryKey) return { ok: false };
  const uniqueSources = [...new Set(rawSources.map((k) => canonicalMockPersonKey(k)).filter((k) => k && k !== primaryKey))];
  if (uniqueSources.length === 0) return { ok: true, primaryKey, mergedKeys: [], consumedKeys: [], undoToken: null };

  const undoSnap = captureMockPersonUndo(primaryKey);
  const { mergedKeys, consumedKeys, record } = absorbMockPersonSources(primaryKey, uniqueSources, rawDisplayName);
  const consumedSet = new Set(consumedKeys);
  migrateMockPersonRulesAndVisibility(primaryKey, consumedSet);
  mergeMockVoiceprints(primaryKey, consumedSet, rawDisplayName);
  updateMockDismissedAfterMerge(primaryKey, mergedKeys, record, rejectedKeys);

  const undoToken = `pm-undo-${++mockPersonUndoSeq}`;
  mockPersonMergeUndos.set(undoToken, undoSnap);
  mockCompanyGraphRevision += 1;
  return { ok: true, primaryKey, mergedKeys, consumedKeys, undoToken };
}

function applyMockUndoMergePeople(p: Record<string, unknown>) {
  const undoToken = mockStringParam(p.undoToken);
  const snap = mockPersonMergeUndos.get(undoToken);
  if (!snap) return { ok: false, primaryKey: null, restored: false };
  mockPersonMergeUndos.delete(undoToken);
  mockOrg.personMerges = snap.prevPersonMerges;
  mockOrg.rules = snap.prevRules;
  mockOrg.hiddenPeople = snap.prevHiddenPeople;
  mockOrg.dismissedPersonMerges = new Set(snap.prevDismissedMerges);
  mockSidebarOrder = {
    ...mockSidebarOrder,
    hidden: {
      companies: [...(mockSidebarOrder.hidden?.companies ?? [])],
      people: [...snap.prevSidebarHiddenPeople],
    },
  };
  mockVoiceprints = snap.prevVoiceprints;
  mockCompanyGraphRevision += 1;
  return { ok: true, primaryKey: snap.primaryKey, restored: true };
}

function applyMockUnmergePersonAlias(p: Record<string, unknown>) {
  const rawPrimary = mockStringParam(p.primaryKey).toLowerCase();
  const rawAlias = mockStringParam(p.aliasKey).toLowerCase();
  const primaryKey = canonicalMockPersonKey(rawPrimary);
  const rec = mockOrg.personMerges.get(primaryKey);
  if (!rec) return { ok: true, changed: false };

  const aliasEmail = rawAlias.includes("@") ? rawAlias : "";
  const nextAliases = rec.aliasKeys.filter((k) => k.toLowerCase() !== rawAlias);
  const nextEmails = aliasEmail ? rec.emails.filter((e) => e.toLowerCase() !== aliasEmail) : [...rec.emails];
  const changed = nextAliases.length !== rec.aliasKeys.length || nextEmails.length !== rec.emails.length;
  if (!changed) return { ok: true, changed: false };

  if (nextAliases.length === 0) mockOrg.personMerges.delete(primaryKey);
  else mockOrg.personMerges.set(primaryKey, { ...rec, aliasKeys: nextAliases, emails: nextEmails });

  mockOrg.dismissedPersonMerges.add(mockMergePairKey(primaryKey, rawAlias));
  const restoredSeed = INITIAL_MOCK_VOICEPRINTS.find((v) => v.personKey.toLowerCase() === rawAlias);
  mockVoiceprints = mockVoiceprints.map((vp) => {
    if (vp.personKey.toLowerCase() !== primaryKey) return vp;
    return {
      ...vp,
      aliasKeys: vp.aliasKeys.filter((k) => k.toLowerCase() !== rawAlias),
      aliasEmails: vp.aliasEmails.filter((e) => e.toLowerCase() !== rawAlias),
      speechSeconds: restoredSeed ? Math.max(20, vp.speechSeconds - restoredSeed.speechSeconds) : vp.speechSeconds,
      sampleCount: restoredSeed ? Math.max(1, vp.sampleCount - restoredSeed.sampleCount) : vp.sampleCount,
      meetingCount: restoredSeed ? Math.max(1, vp.meetingCount - restoredSeed.meetingCount) : vp.meetingCount,
    };
  });
  if (restoredSeed && !mockVoiceprints.some((v) => v.personKey.toLowerCase() === rawAlias)) {
    mockVoiceprints.push({ ...restoredSeed, aliasEmails: [], aliasKeys: [] });
  }
  mockCompanyGraphRevision += 1;
  return { ok: true, changed: true };
}

function applyMockDismissPersonMerge(p: Record<string, unknown>) {
  const keys = mockStringListParam(p.keys);
  for (let i = 0; i < keys.length; i++) {
    for (let j = i + 1; j < keys.length; j++) {
      const ki = keys[i];
      const kj = keys[j];
      if (ki && kj) mockOrg.dismissedPersonMerges.add(mockMergePairKey(ki, kj));
    }
  }
  return { ok: true };
}

function mockOrgApply(method: string, p: Record<string, unknown>): unknown {
  if ((method === "org.addToFolder" || method === "org.removeFromFolder" || method === "org.createFolder") && p.itemId) mockAutoFiled.add(String(p.itemId));
  const f = (id: unknown) => mockOrg.folders.find((x) => x.id === id);
  const isMeeting = (id: unknown) => MOCK_SNAPSHOT.items.some((i) => i.id === id && i.kind === "meeting");
  const file = (itemId: string, folderId: string | null) => {
    if (!isMeeting(itemId)) throw new Error("Only meetings go in projects. Use tags for memos and dictations.");
    mockOrg.folders.forEach((x) => { x.itemIDs = x.itemIDs.filter((i) => i !== itemId); });
    delete mockOrg.filedReason[itemId];
    if (folderId) f(folderId)?.itemIDs.push(itemId);
  };
  switch (method) {
    case "org.createFolder": {
      const name = String(p.name ?? "").trim().replace(/\s+/g, " ");
      if (!name) throw new Error("Give the project a name.");
      if (mockOrg.folders.some((x) => x.name.toLowerCase() === name.toLowerCase())) throw new Error(`A project called “${name}” already exists.`);
      const id = "f-" + Math.random().toString(36).slice(2, 8);
      const tmplId = typeof p.templateId === "string" && p.templateId ? p.templateId : null;
      const folder = { id, name, itemIDs: [] as string[], origin: tmplId ? `template:${tmplId}` : String(p.origin ?? "user"), emoji: normalizeFolderEmoji(typeof p.emoji === "string" ? p.emoji : null) };
      mockOrg.folders.push(folder);
      if (p.itemId) file(String(p.itemId), folder.id);
      return { ok: true, folderId: folder.id };
    }
    case "org.renameFolder": {
      const x = f(p.folderId);
      if (x) {
        x.name = String(p.name).trim();
        if ("emoji" in p) x.emoji = normalizeFolderEmoji(typeof p.emoji === "string" ? p.emoji : null);
      }
      return { ok: true };
    }
    case "org.deleteFolder": {
      const target = f(p.folderId);
      if (target) {
        for (const itemId of target.itemIDs) delete mockOrg.filedReason[itemId];
      }
      mockOrg.folders = mockOrg.folders.filter((x) => x.id !== p.folderId);
      const nextRules = mockOrg.rules.filter((r) => r.folderId !== p.folderId);
      if (nextRules.length !== mockOrg.rules.length) {
        mockOrg.rules = nextRules;
        mockCompanyGraphRevision += 1;
      }
      mockSidebarOrder = { ...mockSidebarOrder, customOrder: { ...mockSidebarOrder.customOrder, folders: mockSidebarOrder.customOrder.folders.filter((id) => id !== p.folderId) } };
      return { ok: true };
    }
    case "org.addToFolder": file(String(p.itemId), String(p.folderId)); return { ok: true };
    case "org.removeFromFolder": file(String(p.itemId), null); return { ok: true };
    case "org.deleteTag": {
      const name = String(p.name ?? "").toLowerCase();
      let changed = false;
      for (const [id, list] of Object.entries(mockOrg.tags)) {
        const kept = list.filter((t) => t.toLowerCase() !== name);
        if (kept.length !== list.length) { mockOrg.tags[id] = kept; changed = true; }
      }
      if (!changed) throw new Error("That tag is no longer used.");
      mockSidebarOrder = {
        ...mockSidebarOrder,
        customOrder: {
          ...mockSidebarOrder.customOrder,
          tags: mockSidebarOrder.customOrder.tags.filter((t) => t.toLowerCase() !== name),
        },
      };
      return { ok: true };
    }
    case "org.setHidden": {
      const section = String(p.section) as "companies" | "people";
      if (section !== "companies" && section !== "people") throw new Error("Couldn’t update sidebar order.");
      const order = normalizeSidebarOrder(mockSidebarOrder);
      const keys = ((p.keys as string[]) ?? []).map((k) => String(k).trim()).filter(Boolean);
      const current = order.hidden![section];
      if (section === "companies") {
        const effectiveKeys = [...keys];
        if (!p.hidden) {
          for (const raw of keys) {
            const rawLower = raw.toLowerCase();
            const rawBare = bareMockCompanyKey(rawLower);
            for (const [cid, rec] of Object.entries(mockOrg.companyLinks)) {
              const cidLower = cid.toLowerCase();
              if (
                cidLower === rawLower ||
                bareMockCompanyKey(cidLower) === rawBare ||
                rec.domains.some((d) => d.toLowerCase() === rawBare)
              ) {
                effectiveKeys.push(cid);
                for (const d of rec.domains) {
                  effectiveKeys.push(d, `co_dom_${d}`);
                }
              }
            }
          }
        }
        const matchKey = (entry: string, target: string) => {
          const eLow = entry.toLowerCase();
          const tLow = target.toLowerCase();
          return eLow === tLow || bareMockCompanyKey(eLow) === bareMockCompanyKey(tLow);
        };
        if (p.hidden) {
          const merged = [...current];
          for (const k of effectiveKeys) {
            if (!merged.some((e) => matchKey(e, k))) merged.push(k);
          }
          order.hidden!.companies = merged;
        } else {
          order.hidden!.companies = current.filter((e) => !effectiveKeys.some((k) => matchKey(e, k)));
        }
      } else {
        const targetSet = new Set(keys.map((k) => k.toLowerCase()));
        if (p.hidden) {
          const merged = [...current];
          for (const k of keys) {
            if (!merged.some((e) => e.toLowerCase() === k.toLowerCase())) merged.push(k);
          }
          order.hidden!.people = merged;
        } else {
          order.hidden!.people = current.filter((e) => !targetSet.has(e.toLowerCase()));
        }
      }
      mockSidebarOrder = order;
      return { ok: true, sidebarOrder: normalizeSidebarOrder(mockSidebarOrder) };
    }
    case "org.setTags": { mockOrg.tags[String(p.itemId)] = mergeTagLists([], p.tags as string[]); return { ok: true }; }
    case "org.autoTag": {
      // Swift's topic rules (OrganizationSuggester.topicAutoTagRules), up to 3, on the
      // title plus the stored notes for meetings, merged into the existing tags.
      const itemId = String(p.itemId ?? "");
      const it = MOCK_SNAPSHOT.items.find((x) => x.id === itemId);
      if (!it) return { ok: false, tags: mockOrg.tags[itemId] ?? [] };
      const existing = mockOrg.tags[itemId] ?? [];
      let text = it.text;
      if (it.kind === "meeting") {
        const d = mockMeetingDetail(itemId);
        text = [d.enhancedNotes, d.summary, d.userNotes, d.postMeetingNotes].filter(Boolean).join(" ");
      }
      const merged = mergeTagLists(existing, topicTags(it.title, text).slice(0, 3));
      mockOrg.tags[itemId] = merged;
      return { ok: true, tags: merged };
    }
    case "org.setPersonCompany": {
      const email = String(p.email ?? "").trim().toLowerCase();
      if (!email) return { ok: true, companyId: null, changed: false, undo: null };
      const { emailDom, isGeneric, priorExplicitId, wasExcluded, effectivePriorId } = resolveMockPersonState(email);

      const rawCid = typeof p.companyId === "string" && p.companyId.trim() ? p.companyId.trim() : null;
      const extracted = rawCid && rawCid.toLowerCase().startsWith("co_dom_") ? rawCid.slice(7).toLowerCase() : null;
      const existingTargetId = rawCid
        ? (Object.keys(mockOrg.companyLinks).find((k) => k.toLowerCase() === rawCid.toLowerCase())
          ?? (extracted ? Object.keys(mockOrg.companyLinks).find((k) => mockOrg.companyLinks[k]?.domains.includes(extracted)) : undefined))
        : undefined;

      if (rawCid) {
        if (existingTargetId) {
          const existingRec = mockOrg.companyLinks[existingTargetId]!;
          if (
            existingTargetId.toLowerCase() === effectivePriorId?.toLowerCase()
            && !existingRec.hidden
            && !wasExcluded
            && (!priorExplicitId || priorExplicitId === existingTargetId)
          ) {
            return { ok: true, companyId: existingTargetId, changed: false, undo: null };
          }
        } else if (extracted && `co_dom_${extracted}` === effectivePriorId?.toLowerCase() && !priorExplicitId && !wasExcluded) {
          return { ok: true, companyId: `co_dom_${extracted}`, changed: false, undo: null };
        }
      } else if (!priorExplicitId && (isGeneric || wasExcluded)) {
        return { ok: true, companyId: null, changed: false, undo: null };
      }

      const beforeJSON = JSON.stringify(mockOrg.companyLinks);
      for (const rec of Object.values(mockOrg.companyLinks)) {
        rec.members = rec.members.filter((m) => m !== email);
      }
      let assignedId: string | null = null;
      let targetCompanyId: string | null = null;
      let createdTargetCompany = false;
      let previousTargetHidden: boolean | null = null;
      let previousTargetExplicit: boolean | null = null;
      if (rawCid) {
        const resolvedId = existingTargetId ?? rawCid;
        const existingRec = mockOrg.companyLinks[resolvedId];
        createdTargetCompany = !existingRec;
        previousTargetHidden = existingRec ? Boolean(existingRec.hidden) : null;
        previousTargetExplicit = existingRec ? Boolean(existingRec.explicit) : null;
        mockOrg.companyLinks[resolvedId] ??= { domains: extracted ? [extracted] : [], members: [], excluded: [], explicit: false };
        const rec = mockOrg.companyLinks[resolvedId]!;
        rec.excluded = rec.excluded.filter((e) => e !== email);
        rec.hidden = false;
        rec.explicit = true;
        if (!emailDom || !rec.domains.includes(emailDom)) {
          if (!rec.members.includes(email)) rec.members.push(email);
        }
        assignedId = resolvedId;
        targetCompanyId = resolvedId;
      } else if (emailDom && !isGeneric) {
        const domId = `co_dom_${emailDom}`;
        const ownerId = Object.keys(mockOrg.companyLinks).find((k) => mockOrg.companyLinks[k]?.domains.includes(emailDom)) ?? domId;
        const existingDomRec = mockOrg.companyLinks[ownerId];
        createdTargetCompany = !existingDomRec;
        previousTargetHidden = existingDomRec ? Boolean(existingDomRec.hidden) : null;
        previousTargetExplicit = existingDomRec ? Boolean(existingDomRec.explicit) : null;
        mockOrg.companyLinks[ownerId] ??= { domains: [emailDom], members: [], excluded: [], explicit: false };
        if (!mockOrg.companyLinks[ownerId]!.excluded.includes(email)) {
          mockOrg.companyLinks[ownerId]!.excluded.push(email);
        }
        targetCompanyId = ownerId;
      }
      if (JSON.stringify(mockOrg.companyLinks) !== beforeJSON) {
        mockCompanyGraphRevision += 1;
      }
      const undo: CompanyLinkUndo = {
        targetCompanyId,
        email,
        previousExplicitCompanyId: priorExplicitId,
        wasExcluded,
        createdTargetCompany,
        previousTargetHidden,
        previousTargetExplicit,
        expectedCompanyId: assignedId,
        expectsUnlinked: assignedId === null,
        expectedRevision: mockCompanyGraphRevision,
      };
      return { ok: true, companyId: assignedId, changed: true, undo };
    }
    case "org.addCompanyDomain": {
      const cid = String(p.companyId ?? "").trim();
      const domain = String(p.domain ?? "").trim().toLowerCase();
      const email = typeof p.email === "string" ? p.email.trim().toLowerCase() : "";
      if (!cid || !domain) return { ok: false };
      const extracted = cid.toLowerCase().startsWith("co_dom_") ? cid.slice(7).toLowerCase() : null;
      const existingTargetId = Object.keys(mockOrg.companyLinks).find((k) => k.toLowerCase() === cid.toLowerCase())
        ?? (extracted ? Object.keys(mockOrg.companyLinks).find((k) => mockOrg.companyLinks[k]?.domains.includes(extracted)) : undefined);
      const targetId = existingTargetId ?? cid;
      const existingTargetRec = existingTargetId ? mockOrg.companyLinks[existingTargetId] : undefined;
      const createdTargetCompany = !existingTargetRec;
      const previousTargetHidden = existingTargetRec ? Boolean(existingTargetRec.hidden) : null;
      const previousTargetExplicit = existingTargetRec ? Boolean(existingTargetRec.explicit) : null;
      const domainAdded = existingTargetRec ? !existingTargetRec.domains.includes(domain) : extracted !== domain;
      const personState = email ? resolveMockPersonState(email) : null;
      const emailDom = personState?.emailDom ?? null;
      const priorExplicitId = personState?.priorExplicitId ?? null;
      const wasExcluded = personState?.wasExcluded ?? false;
      const effectivePriorId = personState?.effectivePriorId ?? null;
      const targetWasHidden = Boolean(previousTargetHidden);
      const personNeedsChange = Boolean(email) && (
        targetId.toLowerCase() !== effectivePriorId?.toLowerCase()
        || wasExcluded
        || (priorExplicitId !== null && priorExplicitId.toLowerCase() !== targetId.toLowerCase())
      );
      if (!domainAdded && !targetWasHidden && !personNeedsChange) {
        return { ok: true, changed: false, undo: null };
      }

      const beforeJSON = JSON.stringify(mockOrg.companyLinks);
      const previousDomainOwnerEntry = domainAdded
        ? Object.entries(mockOrg.companyLinks).find(([k, rec]) => k !== targetId && rec.domains.includes(domain))
        : undefined;
      const previousDomainOwnerId = previousDomainOwnerEntry?.[0] ?? null;
      const previousDomainOwnerIndex = previousDomainOwnerEntry
        ? previousDomainOwnerEntry[1].domains.indexOf(domain)
        : null;
      mockOrg.companyLinks[targetId] ??= { domains: extracted ? [extracted] : [], members: [], excluded: [], explicit: false };
      const target = mockOrg.companyLinks[targetId]!;
      const carriedExcludedEmails: string[] = [];
      if (domainAdded) {
        for (const [k, rec] of Object.entries(mockOrg.companyLinks)) {
          if (k === targetId || !rec.domains.includes(domain)) continue;
          rec.domains = rec.domains.filter((d) => d !== domain);
          if (!rec.hidden) {
            for (const ex of rec.excluded) {
              if (ex !== email && !target.excluded.includes(ex) && !carriedExcludedEmails.includes(ex)) {
                carriedExcludedEmails.push(ex);
              }
            }
          }
        }
        target.excluded.push(...carriedExcludedEmails);
        if (!target.domains.includes(domain)) target.domains.push(domain);
      }
      target.hidden = false;
      target.explicit = true;
      if (email) {
        for (const rec of Object.values(mockOrg.companyLinks)) {
          rec.members = rec.members.filter((m) => m !== email);
        }
        target.excluded = target.excluded.filter((e) => e !== email);
        if (!emailDom || !target.domains.includes(emailDom)) {
          if (!target.members.includes(email)) target.members.push(email);
        }
      }
      if (JSON.stringify(mockOrg.companyLinks) !== beforeJSON) {
        mockCompanyGraphRevision += 1;
      }
      const movedOrChangedPerson = personNeedsChange || (domainAdded && emailDom === domain && priorExplicitId?.toLowerCase() === targetId.toLowerCase());
      const undo: CompanyLinkUndo = {
        targetCompanyId: targetId,
        addedDomain: domainAdded ? domain : null,
        previousDomainOwnerId,
        previousDomainOwnerIndex,
        carriedExcludedEmails: carriedExcludedEmails.length ? carriedExcludedEmails : null,
        email: movedOrChangedPerson ? email : null,
        previousExplicitCompanyId: movedOrChangedPerson ? priorExplicitId : null,
        wasExcluded: movedOrChangedPerson ? wasExcluded : false,
        createdTargetCompany,
        previousTargetHidden,
        previousTargetExplicit,
        expectedCompanyId: movedOrChangedPerson ? targetId : null,
        expectsUnlinked: false,
        expectedRevision: mockCompanyGraphRevision,
      };
      return { ok: true, changed: true, undo };
    }
    case "org.removeCompanyDomain": {
      const cid = String(p.companyId ?? "");
      const domain = String(p.domain ?? "").trim().toLowerCase();
      let nextId = cid;
      const cur = mockOrg.companyLinks[cid] ?? {
        domains: cid.startsWith("co_dom_") ? [cid.slice(7).toLowerCase()] : [],
        members: [],
        excluded: [],
      };
      if (cur.domains.length > 1 || cur.members.length > 0 || !cid.toLowerCase().startsWith("co_dom_")) {
        const beforeJSON = JSON.stringify(mockOrg.companyLinks);
        const remaining = cur.domains.filter((d) => d !== domain);
        if (cid.toLowerCase() === `co_dom_${domain}`) {
          nextId = remaining[0] ? `co_dom_${remaining[0]}` : `co_${cid.slice(7)}`;
        }
        delete mockOrg.companyLinks[cid];
        mockOrg.companyLinks[nextId] = { ...cur, domains: remaining, explicit: true };
        if (JSON.stringify(mockOrg.companyLinks) !== beforeJSON) {
          mockCompanyGraphRevision += 1;
        }
        if (nextId !== cid) {
          migrateMockSidebarCompanyKey(cid, domain, nextId);
        }
      }
      return { ok: true, companyId: nextId };
    }
    case "org.undoCompanyLink": {
      const undo = p as CompanyLinkUndo;
      if (typeof undo.expectedRevision !== "number" || undo.expectedRevision !== mockCompanyGraphRevision) {
        return { ok: true, companyId: null, changed: false };
      }
      let targetKey = undo.targetCompanyId ?? null;
      if (undo.addedDomain) {
        const dom = undo.addedDomain.toLowerCase();
        const cur = targetKey ? mockOrg.companyLinks[targetKey] : undefined;
        if (!cur || !cur.domains.includes(dom) || !(cur.domains.length > 1 || cur.members.length > 0 || !targetKey!.toLowerCase().startsWith("co_dom_"))) {
          return { ok: true, companyId: null, changed: false };
        }
      }
      const rawUndoEmail = undo.email?.trim().toLowerCase() ?? "";
      if (rawUndoEmail) {
        const { isGeneric, priorExplicitId, wasExcluded: curExcluded, effectivePriorId: curEffectiveId } = resolveMockPersonState(rawUndoEmail);
        if (undo.expectedCompanyId) {
          if (curEffectiveId?.toLowerCase() !== undo.expectedCompanyId.toLowerCase()) {
            return { ok: true, companyId: null, changed: false };
          }
        } else if (undo.expectsUnlinked) {
          if (priorExplicitId || curEffectiveId !== null || (!isGeneric && !curExcluded)) {
            return { ok: true, companyId: null, changed: false };
          }
        } else if (targetKey && curEffectiveId?.toLowerCase() !== targetKey.toLowerCase()) {
          return { ok: true, companyId: null, changed: false };
        }
      } else if (!undo.addedDomain && undo.previousTargetHidden === true) {
        const cur = targetKey ? mockOrg.companyLinks[targetKey] : undefined;
        if (!cur || cur.hidden) return { ok: true, companyId: null, changed: false };
      }

      const beforeJSON = JSON.stringify(mockOrg.companyLinks);
      let removalId: string | null = null;
      if (undo.addedDomain && targetKey) {
        const dom = undo.addedDomain.toLowerCase();
        const cur = mockOrg.companyLinks[targetKey];
        if (cur && cur.domains.includes(dom) && (cur.domains.length > 1 || cur.members.length > 0 || !targetKey.toLowerCase().startsWith("co_dom_"))) {
          const remaining = cur.domains.filter((d) => d !== dom);
          const carried = new Set((undo.carriedExcludedEmails ?? []).map((e) => e.toLowerCase()));
          const filteredExcluded = cur.excluded.filter((e) => !carried.has(e.toLowerCase()));
          const prevTargetKey = targetKey;
          let nextId = targetKey;
          if (targetKey.toLowerCase() === `co_dom_${dom}`) {
            nextId = remaining[0] ? `co_dom_${remaining[0]}` : `co_${targetKey.slice(7)}`;
          }
          delete mockOrg.companyLinks[targetKey];
          mockOrg.companyLinks[nextId] = { ...cur, domains: remaining, excluded: filteredExcluded };
          targetKey = nextId;
          removalId = nextId;
          migrateMockSidebarCompanyKey(prevTargetKey, dom, nextId);
          if (undo.previousDomainOwnerId && undo.previousDomainOwnerId !== nextId) {
            const prevOwner = mockOrg.companyLinks[undo.previousDomainOwnerId];
            if (prevOwner && !prevOwner.domains.includes(dom)) {
              if (typeof undo.previousDomainOwnerIndex === "number") {
                const clamped = Math.min(Math.max(0, Math.trunc(undo.previousDomainOwnerIndex)), prevOwner.domains.length);
                prevOwner.domains.splice(clamped, 0, dom);
              } else {
                prevOwner.domains.push(dom);
              }
            }
          }
        }
      }
      if (rawUndoEmail) {
        const emailDom = domainOf(rawUndoEmail);
        for (const rec of Object.values(mockOrg.companyLinks)) {
          rec.members = rec.members.filter((m) => m !== rawUndoEmail);
        }
        if (undo.previousExplicitCompanyId && mockOrg.companyLinks[undo.previousExplicitCompanyId]) {
          const prevRec = mockOrg.companyLinks[undo.previousExplicitCompanyId]!;
          prevRec.excluded = prevRec.excluded.filter((e) => e !== rawUndoEmail);
          if (!prevRec.members.includes(rawUndoEmail)) prevRec.members.push(rawUndoEmail);
        }
        if (undo.wasExcluded && emailDom && !PERSONAL.has(emailDom)) {
          const ownerId = Object.keys(mockOrg.companyLinks).find((k) => mockOrg.companyLinks[k]?.domains.includes(emailDom)) ?? `co_dom_${emailDom}`;
          mockOrg.companyLinks[ownerId] ??= { domains: [emailDom], members: [], excluded: [], explicit: false };
          if (!mockOrg.companyLinks[ownerId]!.excluded.includes(rawUndoEmail)) {
            mockOrg.companyLinks[ownerId]!.excluded.push(rawUndoEmail);
          }
        } else if (emailDom && !PERSONAL.has(emailDom)) {
          for (const rec of Object.values(mockOrg.companyLinks)) {
            if (rec.domains.includes(emailDom)) rec.excluded = rec.excluded.filter((e) => e !== rawUndoEmail);
          }
        }
      }
      if (targetKey && mockOrg.companyLinks[targetKey]) {
        const rec = mockOrg.companyLinks[targetKey]!;
        if (undo.createdTargetCompany && rec.members.length === 0 && rec.excluded.length === 0 && !rec.hidden && rec.domains.length <= 1) {
          delete mockOrg.companyLinks[targetKey];
        } else {
          if (undo.previousTargetExplicit === false && rec.members.length === 0 && rec.domains.length <= 1) {
            rec.explicit = false;
          }
          if (undo.previousTargetHidden === true) rec.hidden = true;
        }
      }
      const changed = JSON.stringify(mockOrg.companyLinks) !== beforeJSON;
      if (changed) mockCompanyGraphRevision += 1;
      return { ok: true, companyId: removalId, changed };
    }
    case "org.mergePeople":
      return applyMockMergePeople(p);
    case "org.undoMergePeople":
      return applyMockUndoMergePeople(p);
    case "org.unmergePersonAlias":
      return applyMockUnmergePersonAlias(p);
    case "org.dismissPersonMerge":
      return applyMockDismissPersonMerge(p);
    case "org.mergeCompanies": {
      const fromId = String(p.fromId ?? "").trim();
      const intoId = String(p.intoId ?? "").trim();
      if (!fromId || !intoId || fromId === intoId) return { ok: true };
      const intoResolved = canonicalMockCompanyId(intoId);
      const fromResolved = canonicalMockCompanyId(fromId);
      if (!fromResolved || !intoResolved || fromResolved.toLowerCase() === intoResolved.toLowerCase()) {
        return { ok: true };
      }
      const beforeJSON = JSON.stringify(mockOrg.companyLinks);
      const defaultDomains = (cid: string) =>
        cid.toLowerCase().startsWith("co_dom_") ? [cid.slice(7).toLowerCase()] : [];
      const from = mockOrg.companyLinks[fromResolved] ?? { domains: defaultDomains(fromResolved), members: [], excluded: [] };
      const into = mockOrg.companyLinks[intoResolved] ?? { domains: defaultDomains(intoResolved), members: [], excluded: [] };
      const intoIdLower = intoResolved.toLowerCase();
      const intoExistingDomains = new Set(into.domains.map((d) => d.toLowerCase()));
      const fromDomains = from.domains.map((d) => d.toLowerCase());
      into.domains = [...new Set([...into.domains, ...from.domains])];
      into.members = [...new Set([...into.members, ...from.members])];
      mockOrg.companyLinks[intoResolved] = into;
      delete mockOrg.companyLinks[fromResolved];
      if (JSON.stringify(mockOrg.companyLinks) !== beforeJSON) {
        mockCompanyGraphRevision += 1;
      }
      const rawPruneCandidates = new Set<string>([fromResolved.toLowerCase()]);
      const addIfConsumed = (rawKey: string) => {
        const lower = rawKey.toLowerCase();
        if (!lower || lower === intoIdLower || intoExistingDomains.has(lower)) return;
        if (lower.startsWith("co_dom_")) {
          const bare = lower.slice(7);
          if (bare && !intoExistingDomains.has(bare) && bare !== intoIdLower) {
            rawPruneCandidates.add(lower);
            rawPruneCandidates.add(bare);
          }
        } else {
          rawPruneCandidates.add(lower);
        }
      };
      addIfConsumed(fromId);
      for (const dl of fromDomains) {
        if (!intoExistingDomains.has(dl) && dl !== intoIdLower && `co_dom_${dl}` !== intoIdLower) {
          rawPruneCandidates.add(dl);
          rawPruneCandidates.add(`co_dom_${dl}`);
        }
      }
      const shouldKeepCompanyKey = (id: string) => !rawPruneCandidates.has(id.trim().toLowerCase());
      mockSidebarOrder = {
        ...mockSidebarOrder,
        customOrder: {
          ...mockSidebarOrder.customOrder,
          companies: mockSidebarOrder.customOrder.companies.filter(shouldKeepCompanyKey),
        },
        hidden: {
          companies: (mockSidebarOrder.hidden?.companies ?? []).filter(shouldKeepCompanyKey),
          people: [...(mockSidebarOrder.hidden?.people ?? [])],
        },
      };
      return { ok: true };
    }
    case "org.setSelf": {
      const email = String(p.email ?? "").trim().toLowerCase();
      if (p.isSelf) {
        if (!mockOrg.selfEmails.includes(email)) mockOrg.selfEmails.push(email);
      } else {
        mockOrg.selfEmails = mockOrg.selfEmails.filter((e) => e !== email);
      }
      mockFullSettings = { ...mockFullSettings, selfEmails: [...mockOrg.selfEmails] };
      return { ok: true };
    }
    case "org.hideEntity": {
      const key = String(p.key ?? "").toLowerCase();
      if (p.kind === "person") {
        if (p.hidden) {
          if (!mockOrg.hiddenPeople.includes(key)) mockOrg.hiddenPeople.push(key);
        } else {
          mockOrg.hiddenPeople = mockOrg.hiddenPeople.filter((x) => x !== key);
        }
      } else if (p.kind === "company") {
        const beforeJSON = JSON.stringify(mockOrg.companyLinks);
        mockOrg.companyLinks[key] ??= { domains: key.startsWith("co_dom_") ? [key.slice(7)] : [], members: [], excluded: [] };
        mockOrg.companyLinks[key].hidden = Boolean(p.hidden);
        if (!p.hidden) {
          mockOrg.companyLinks[key].explicit = true;
        }
        if (JSON.stringify(mockOrg.companyLinks) !== beforeJSON) {
          mockCompanyGraphRevision += 1;
        }
      }
      return { ok: true };
    }
    case "org.addRule": {
      const kind = p.kind as FilingRuleDTO["kind"];
      const trimmedFolder = String(p.folderId ?? "").trim();
      const trimmedValue = String(p.value ?? "").trim();
      if (!trimmedFolder || !trimmedValue) return { ok: false };
      const value = kind === "titleContains" ? trimmedValue : trimmedValue.toLowerCase();
      const existingIdx = mockOrg.rules.findIndex((r) => mockRuleMatchesEntity(r, kind, value));
      if (existingIdx >= 0) {
        const existing = mockOrg.rules[existingIdx]!;
        if (existing.folderId !== trimmedFolder) {
          mockOrg.rules[existingIdx] = { ...existing, folderId: trimmedFolder };
          mockCompanyGraphRevision += 1;
        }
        return { ok: true, folderId: trimmedFolder, ruleId: existing.id };
      }
      const rule: FilingRuleDTO = { id: `r-${++mockRuleSeq}`, folderId: trimmedFolder, kind, value };
      mockOrg.rules = [...mockOrg.rules, rule];
      mockCompanyGraphRevision += 1;
      return { ok: true, folderId: rule.folderId, ruleId: rule.id };
    }
    case "org.removeRule": {
      const nextRules = mockOrg.rules.filter((r) => r.id !== p.ruleId);
      if (nextRules.length !== mockOrg.rules.length) {
        mockOrg.rules = nextRules;
        mockCompanyGraphRevision += 1;
      }
      return { ok: true };
    }
    case "org.setEntityRule": {
      const kind = p.kind as FilingRuleDTO["kind"];
      const rawValue = String(p.value ?? "").trim();
      const value = kind === "titleContains" ? rawValue : rawValue.toLowerCase();
      if (!value) return { ok: true, changed: false, filedCount: 0, ruleUndo: null };
      const rawFolderId = typeof p.folderId === "string" && p.folderId.trim() ? p.folderId.trim() : null;
      const applyToExisting = typeof p.applyToExisting === "boolean" ? p.applyToExisting : undefined;
      const maxAffectedCount = typeof p.maxAffectedCount === "number" ? p.maxAffectedCount : undefined;
      if (applyToExisting !== undefined && rawFolderId && !f(rawFolderId)) {
        throw new Error("That project no longer exists.");
      }
      const matchingIndices: number[] = [];
      mockOrg.rules.forEach((r, idx) => {
        if (mockRuleMatchesEntity(r, kind, value)) matchingIndices.push(idx);
      });
      const previousRules: PreviousRuleSnapshot[] = matchingIndices.map((index) => ({
        index,
        rule: { ...mockOrg.rules[index]! },
      }));
      const previousFolderId = matchingIndices.length > 0 ? mockOrg.rules[matchingIndices[0]!]!.folderId : null;
      let nextRules = mockOrg.rules;
      let rulesChanged = false;
      if (rawFolderId) {
        if (matchingIndices.length > 0) {
          const firstIdx = matchingIndices[0]!;
          const first = mockOrg.rules[firstIdx]!;
          if (matchingIndices.length !== 1 || first.folderId !== rawFolderId || first.value !== value) {
            const dupSet = new Set(matchingIndices.slice(1));
            nextRules = mockOrg.rules
              .map((r, idx) => (idx === firstIdx ? { ...r, folderId: rawFolderId, value } : r))
              .filter((_r, idx) => !dupSet.has(idx));
            rulesChanged = true;
          }
        } else {
          nextRules = [...mockOrg.rules, { id: `r-${++mockRuleSeq}`, folderId: rawFolderId, kind, value }];
          rulesChanged = true;
        }
      } else if (matchingIndices.length > 0) {
        const matchSet = new Set(matchingIndices);
        nextRules = mockOrg.rules.filter((_r, idx) => !matchSet.has(idx));
        rulesChanged = true;
      }

      if (applyToExisting === undefined || !rawFolderId || (kind !== "company" && kind !== "person")) {
        if (rulesChanged) {
          mockOrg.rules = nextRules;
          mockCompanyGraphRevision += 1;
          const undo: EntityRuleUndo = {
            kind,
            value,
            previousFolderId,
            targetFolderId: rawFolderId,
            movedMeetings: [],
            skippedHandledIds: [],
            previousRules,
            expectedRevision: mockCompanyGraphRevision,
          };
          return { ok: true, changed: true, filedCount: 0, ruleUndo: undo };
        }
        return { ok: true, changed: false, filedCount: 0, ruleUndo: null };
      }

      const own = new Set(
        mockOrg.selfEmails.map((e) => domainOf(e)).filter((d): d is string => !!d && !PERSONAL.has(d)),
      );
      const liveFolderIds = new Set(mockOrg.folders.map((x) => x.id));
      const conflictingPersonRules = mockOrg.rules.filter(
        (r) =>
          r.kind === "person" &&
          liveFolderIds.has(r.folderId) &&
          r.folderId !== rawFolderId &&
          !(kind === "person" && r.value.toLowerCase() === value.toLowerCase()),
      );
      const targetCompanyIds = mockCompanyRuleKeys(value);

      const currentFolderOf = (itemId: string) => mockOrg.folders.find((x) => x.itemIDs.includes(itemId))?.id ?? null;
      const matchingMeetings = MOCK_SNAPSHOT.items.filter((it) => {
        if (it.kind !== "meeting" || mockDeletedIds.has(it.id)) return false;
        const ppl = it.people ?? [];
        if (
          conflictingPersonRules.some((r) =>
            ppl.some((per) => {
              const pKey = mockPersonRuleKey(per);
              return !!pKey && pKey === r.value.trim().toLowerCase();
            }),
          )
        ) {
          return false;
        }
        if (kind === "person") {
          return ppl.some((per) => mockPersonRuleKey(per) === value);
        }
        return ppl.some((per) => {
          const co = resolveMockCompany(per.email, own);
          if (!co) return false;
          return (
            targetCompanyIds.has(co.id.toLowerCase()) ||
            (co.domain ? targetCompanyIds.has(co.domain.toLowerCase()) : false)
          );
        });
      });

      if (applyToExisting) {
        const eligible = matchingMeetings.filter((it) => {
          const cur = currentFolderOf(it.id);
          if (cur === rawFolderId) return false;
          if (cur === null) return true;
          return previousFolderId !== null && cur === previousFolderId && mockOrg.filedReason[it.id] === "rule";
        });
        if (maxAffectedCount !== undefined && eligible.length > maxAffectedCount) {
          return {
            ok: true,
            changed: false,
            filedCount: 0,
            ruleUndo: null,
            confirmationRequired: true,
            affectedCount: eligible.length,
          };
        }
        if (!rulesChanged && eligible.length === 0) {
          return { ok: true, changed: false, filedCount: 0, ruleUndo: null };
        }
        const movedMeetings: MovedMeetingUndo[] = eligible.map((it) => ({
          meetingId: it.id,
          previousFolderId: currentFolderOf(it.id),
          previousFiledReason: mockOrg.filedReason[it.id] ?? null,
          wasHandled: mockAutoFiled.has(it.id),
        }));
        mockOrg.rules = nextRules;
        for (const it of eligible) {
          file(it.id, rawFolderId);
          mockOrg.filedReason[it.id] = "rule";
          mockAutoFiled.add(it.id);
        }
        mockCompanyGraphRevision += 1;
        const undo: EntityRuleUndo = {
          kind,
          value,
          previousFolderId,
          targetFolderId: rawFolderId,
          movedMeetings,
          skippedHandledIds: [],
          previousRules,
          expectedRevision: mockCompanyGraphRevision,
        };
        return { ok: true, changed: true, filedCount: eligible.length, ruleUndo: undo };
      } else {
        const skippedHandledIds = matchingMeetings
          .filter((it) => currentFolderOf(it.id) === null && !mockAutoFiled.has(it.id))
          .map((it) => it.id);
        if (!rulesChanged && skippedHandledIds.length === 0) {
          return { ok: true, changed: false, filedCount: 0, ruleUndo: null };
        }
        mockOrg.rules = nextRules;
        for (const id of skippedHandledIds) mockAutoFiled.add(id);
        mockCompanyGraphRevision += 1;
        const undo: EntityRuleUndo = {
          kind,
          value,
          previousFolderId,
          targetFolderId: rawFolderId,
          movedMeetings: [],
          skippedHandledIds,
          previousRules,
          expectedRevision: mockCompanyGraphRevision,
        };
        return { ok: true, changed: true, filedCount: 0, ruleUndo: undo };
      }
    }
    case "org.undoEntityRule": {
      const undo = p as unknown as EntityRuleUndo;
      if (typeof undo.expectedRevision !== "number" || undo.expectedRevision !== mockCompanyGraphRevision) {
        return { ok: true, changed: false, restoredCount: 0 };
      }
      const kind = undo.kind;
      const value = kind === "titleContains" ? undo.value.trim() : undo.value.trim().toLowerCase();
      if (!value) return { ok: true, changed: false, restoredCount: 0 };
      const currentFolder = mockOrg.rules.find((r) => mockRuleMatchesEntity(r, kind, value))?.folderId ?? null;
      const targetNorm = undo.targetFolderId ?? null;
      if (currentFolder !== targetNorm) {
        return { ok: true, changed: false, restoredCount: 0 };
      }
      const prevRuleFolder = undo.previousFolderId && f(undo.previousFolderId) ? undo.previousFolderId : null;
      const matchingIndices: number[] = [];
      mockOrg.rules.forEach((r, idx) => {
        if (mockRuleMatchesEntity(r, kind, value)) matchingIndices.push(idx);
      });
      const matchSet = new Set(matchingIndices);
      if ((undo.previousRules?.length ?? 0) > 0) {
        const withoutMatches = mockOrg.rules.filter((_r, idx) => !matchSet.has(idx));
        const restored = [...(undo.previousRules ?? [])]
          .sort((a, b) => a.index - b.index)
          .filter((snap) => Boolean(f(snap.rule.folderId)));
        for (const snap of restored) {
          if (!withoutMatches.some((r) => r.id === snap.rule.id)) {
            const pos = Math.min(Math.max(0, snap.index), withoutMatches.length);
            withoutMatches.splice(pos, 0, { ...snap.rule });
          }
        }
        mockOrg.rules = withoutMatches;
      } else if (prevRuleFolder) {
        if (matchingIndices.length > 0) {
          const firstIdx = matchingIndices[0]!;
          const dupSet = new Set(matchingIndices.slice(1));
          mockOrg.rules = mockOrg.rules
            .map((r, idx) => (idx === firstIdx ? { ...r, folderId: prevRuleFolder, value } : r))
            .filter((_r, idx) => !dupSet.has(idx));
        } else {
          mockOrg.rules = [...mockOrg.rules, { id: `r-${++mockRuleSeq}`, folderId: prevRuleFolder, kind, value }];
        }
      } else if (matchingIndices.length > 0) {
        mockOrg.rules = mockOrg.rules.filter((_r, idx) => !matchSet.has(idx));
      }
      const currentFolderOf = (itemId: string) => mockOrg.folders.find((x) => x.itemIDs.includes(itemId))?.id ?? null;
      const safeReverts: MovedMeetingUndo[] = [];
      for (const moved of undo.movedMeetings ?? []) {
        const exists = MOCK_SNAPSHOT.items.some((it) => it.id === moved.meetingId && !mockDeletedIds.has(it.id));
        if (!exists) continue;
        if (currentFolderOf(moved.meetingId) === targetNorm && mockOrg.filedReason[moved.meetingId] === "rule") {
          safeReverts.push(moved);
        }
      }
      for (const moved of safeReverts) {
        const prevLive = moved.previousFolderId ? f(moved.previousFolderId) : undefined;
        file(moved.meetingId, prevLive ? prevLive.id : null);
        if (prevLive && moved.previousFiledReason) {
          mockOrg.filedReason[moved.meetingId] = moved.previousFiledReason;
        }
        if (!moved.wasHandled) {
          mockAutoFiled.delete(moved.meetingId);
        }
      }
      for (const sid of undo.skippedHandledIds ?? []) {
        if (currentFolderOf(sid) === null && mockOrg.filedReason[sid] !== "rule") {
          mockAutoFiled.delete(sid);
        }
      }
      mockCompanyGraphRevision += 1;
      return { ok: true, changed: true, restoredCount: safeReverts.length };
    }
    case "org.dismissFilingSuggestion":
      mockOrg.dismissedFiling.add(String(p.meetingId ?? ""));
      return { ok: true };
    case "org.dismissRuleOffer":
      mockOrg.dismissedRuleOffers.add(String(p.companyId ?? ""));
      return { ok: true };
    case "org.dismissPersonLink":
      mockOrg.dismissedPersonLinks.add(`${String(p.companyId ?? "")}|${String(p.email ?? "")}`);
      return { ok: true };
    case "org.setSidebarOrder": {
      const section = String(p.section ?? "") as SidebarSection;
      const sort = p.sort ? (String(p.sort) as SidebarSortMode) : undefined;
      const order = Array.isArray(p.order) ? p.order.map(String) : undefined;
      mockSidebarOrder = applySidebarOrderUpdate(
        mockSidebarOrder,
        { section, sort, order },
        section === "companies"
          ? { canonicalCompanyKey: (raw) => (findMockCompanyKey(raw) ?? bareMockCompanyKey(raw)).toLowerCase() }
          : undefined,
      );
      return { ok: true, sidebarOrder: normalizeSidebarOrder(mockSidebarOrder) };
    }
  }
  return { ok: false };
}

function mockVoiceStatusSnapshot(): VoiceProfileStatus {
  return {
    ...mockVoiceStatus,
    voiceprintCount: mockVoiceprints.length,
    mergeSuggestionCount: buildMockVoiceMergeOverview().suggestions.length,
  };
}

let mockSettings: QuickSettings = { showInDock: true, launchAtLogin: true, betaUpdates: true, dictationAtBottom: true };

const MOCK_DEEP_LINK_IDS = new Set([
  "claude-code", "claude-desktop", "openclaw", "grokbot", "cursor", "codex", "chatgpt", "zed", "perplexity",
]);

const MOCK_MCP_CLIENTS: MCPClientInfo[] = ([
  ["claude-code", "Claude Code", "", true], ["claude-desktop", "Claude Desktop", "com.anthropic.claudefordesktop", true],
  ["cursor", "Cursor", "com.todesktop.230313mzl4w4u92", true], ["vscode", "VS Code", "com.microsoft.VSCode", true],
  ["chatgpt", "ChatGPT", "com.openai.codex", true], ["codex", "Codex", "", true],
  ["openclaw", "OpenClaw", "ai.openclaw.desktop", true], ["grokbot", "GrokBot", "ai.x.Grok", true],
  ["gemini-cli", "Gemini CLI", "", true], ["copilot-cli", "GitHub Copilot CLI", "", false],
  ["windsurf", "Windsurf", "com.exafunction.windsurf", true], ["cline", "Cline", "", true],
  ["antigravity", "Antigravity", "com.google.antigravity", false], ["jetbrains", "JetBrains AI Assistant", "", false, false],
  ["zed", "Zed", "dev.zed.Zed", true, false], ["amp", "Amp", "", false], ["opencode", "OpenCode", "", true], ["qwen-code", "Qwen Code", "", false],
  ["factory", "Factory Droid", "", false], ["goose", "Goose", "", false, false], ["raycast", "Raycast", "com.raycast.macos", true, false],
  ["lm-studio", "LM Studio", "", false], ["warp", "Warp", "dev.warp.Warp-Stable", false], ["perplexity", "Perplexity", "", false, false],
  ["pi", "pi", "", false], ["mistral-vibe", "Mistral Vibe", "", false, false], ["rex", "Rex", "", false],
] as [string, string, string, boolean, boolean?][]).map(([id, name, bundle, installed, auto]) => ({
  id, name, bundleIds: bundle ? [bundle] : [], installed, auto: auto !== false, configPath: null,
  manualHint: auto === false ? `Open ${name} › Settings › MCP, add a server and paste the command.` : null,
  supportsDeepLink: MOCK_DEEP_LINK_IDS.has(id),
}));

let mockMcp: MCPStatus = {
  enabled: true,
  active: true,
  scriptPath: "/Users/example/.resonant/mcp-server.sh",
  registeredClients: ["Claude Code", "Cursor", "Codex", "Claude Desktop"],
  knownClients: MOCK_MCP_CLIENTS.map((c) => c.name),
  installedClients: MOCK_MCP_CLIENTS.filter((c) => c.installed).map((c) => c.name),
  clients: MOCK_MCP_CLIENTS,
  health: "warn",
  configJson: JSON.stringify({ mcpServers: { resonant: { command: "/Users/example/.resonant/mcp-server.sh" } } }, null, 2),
  codexToml: '[mcp_servers.resonant]\ncommand = "/Users/example/.resonant/mcp-server.sh"\n',
  claudeCliCommand: "claude mcp add resonant -- /Users/example/.resonant/mcp-server.sh",
};

const welcomeDemo = new URLSearchParams(location.search).has("welcome");

let mockFullSettings: FullSettings = {
  showInDock: true,
  launchAtLogin: true,
  betaUpdates: true,
  dictationAtBottom: true,
  hasHardwareNotch: true,
  hotkeyTrigger: "fn",
  hotkeyTriggerLabel: "FN / Globe",
  hotkeyTriggerOptions: [
    { id: "fn", label: "FN / Globe" },
    { id: "rightOption", label: "Right Option" },
    { id: "custom:54", label: "Right Command" },
    { id: "custom:60", label: "Right Shift" },
    { id: "custom:62", label: "Right Control" },
    { id: "custom:58", label: "Left Option" },
    { id: "custom:59", label: "Left Control" },
    { id: "custom:105", label: "F13" },
    { id: "custom:107", label: "F14" },
    { id: "custom:113", label: "F15" },
  ],
  hotkeyMode: "hold",
  hotkeyHoldLockEnabled: true,
  hotkeyDoubleTapLockEnabled: false,
  commandShortcutEnabled: false,
  liveTranscriptPreviewEnabled: true,
  liveFieldStreamingEnabled: false,
  transcriptionLanguage: "en",
  primedLanguages: [],
  inputDeviceUID: null,
  followSystemMicrophone: false,
  availableMics: mockMics,
  memoLiveTranscriptPreviewEnabled: true,
  saveAudioEnabled: true,
  meetingJoinPromptEnabled: true,
  meetingAutoStartEnabled: false,
  meetingAutoStopEnabled: true,
  meetingUseCalendarHints: true,
  meetingUseSelectedMicrophone: false,
  meetingSaveAudio: true,
  meetingDefaultTemplateID: "default",
  meetingIndicatorStyle: "screenEdge",
  templates: [
    { id: "default", name: "Standard notes" },
    { id: "one_on_one", name: "1:1 check-in" },
    { id: "customer", name: "Customer discovery" },
  ],
  calendarAuthorized: true,
  isLoggedIn: true,
  userEmail: "thomas@supercenter.app",
  userDisplayName: "Thomas",
  notchHidden: false,
  notchIdleVisible: false,
  overlayMode: "notch",
  dictationIndicatorStyle: "bottomPill",
  bottomPillLayout: "glass",
  glassPillClearGlass: false,
  glassCircleEnabled: false,
  glassCircleHideWhenIdle: false,
  glassCirclePositionPinned: false,
  isGlassCircleAtHome: true,
  labsAllIndicatorsEnabled: false,
  labsMeetingTagsEnabled: false,
  labsSmartAutoStopEnabled: false,
  glassOnlyIndicators: true,
  pinnedDisplayId: null,
  availableDisplays: mockDisplays,
  glassOrbSize: "medium",
  glassOrbTint: "clear",
  glassOrbOpacity: 1,
  glassOrbPositionX: 0.5,
  glassOrbPositionY: 0,
  recoverableDictationIssueNoticesEnabled: true,
  dictationOrbHue: 0.6,
  defaultOrbHue: 0.6,
  soundsEnabled: true,
  soundsVolume: 0.5,
  currentLevelName: "Wordsmith",
  currentLevelNumber: 4,
  currentLevelIndex: 3,
  totalWords: 3420,
  levelProgress: 0.6,
  wordsToNextLevel: 1580,
  levelColors: [
    { index: 0, name: "Rookie", abbreviation: "RK", minWords: 0, hue: 0.6, hex: "#6B7280", unlocked: true },
    { index: 1, name: "Talker", abbreviation: "TK", minWords: 100, hue: 0.6, hex: "#3B82F6", unlocked: true },
    { index: 2, name: "Chatterbox", abbreviation: "CB", minWords: 500, hue: 0.52, hex: "#06B6D4", unlocked: true },
    { index: 3, name: "Wordsmith", abbreviation: "WS", minWords: 1000, hue: 0.44, hex: "#10B981", unlocked: true },
    { index: 4, name: "Narrator", abbreviation: "NR", minWords: 5000, hue: 0.24, hex: "#84CC16", unlocked: false },
  ],
  hotkeyAlternateTriggers: [],
  hotkeyShortcutsLegend: [
    { id: "dictate", action: "Dictate", prefix: "Hold", keys: ["fn"] },
    { id: "lock-space", action: "Hands-free", prefix: null, keys: ["fn", "Space"] },
    { id: "memo", action: "Memo", prefix: null, keys: ["fn", "⌃ Control"] },
    { id: "command", action: "Command", prefix: null, keys: ["fn", "⇧ Shift"] },
  ],
  fnFallbackReason: null,
  copyToClipboardEnabled: true,
  autoSendEnabled: false,
  pasteDeliveryMode: "auto",
  microphoneSelection: "systemDefault",
  microphonePriorityUIDs: ["BuiltInMicrophoneDevice", "usb-podmic"],
  microphoneDeviceNames: { BuiltInMicrophoneDevice: "MacBook Pro Microphone", "usb-podmic": "Røde PodMic USB" },
  resolvedInputDeviceName: "MacBook Pro Microphone",
  inputRoutingMessage: null,
  isLidClosed: false,
  pauseMediaWhileRecording: false,
  duckSystemAudioWhileRecording: true,
  lowLatencyMode: false,
  hotMicEnabled: false,
  hotWord: "hey resonant",
  autoPunctuationEnabled: true,
  removeFillersEnabled: true,
  removeFalseStartsEnabled: true,
  itnEnabled: true,
  bulletPointsEnabled: true,
  vocabularyBoostEnabled: true,
  polishLevelChat: "clean",
  polishLevelEmail: "polished",
  polishLevelOther: "clean",
  writingStyleRules: [],
  dictationFinishingMode: "balanced",
  selectionTransformEnabled: true,
  emailSignoffName: "Thomas",
  emailSignatureEnabled: false,
  cloudPersonalizationExamplesEnabled: false,
  meetingRecordingEnabled: true,
  meetingSummarizationEnabled: true,
  meetingSummaryStyle: "standard",
  meetingEnhancementMode: "automatic",
  meetingAutoOpenEnhancedNotes: false,
  meetingAutoOpenFloatingNotes: false,
  meetingAutoOpenLiveNotes: true,
  meetingVoiceprintLearningEnabled: true,
  meetingWebhookEnabled: false,
  meetingWebhookURL: "",
  meetingWebhookSecret: "",
  meetingScreenContextEnabled: true,
  meetingScreenContextMode: "auto_share",
  meetingScreenContextVisualAI: "diagrams",
  meetingScreenContextSaveThumbnails: true,
  screenRecordingAuthorized: true,
  peopleGravatarLookupEnabled: true,
  selfEmails: ["thomas@supercenter.app"],
  detectedSelfEmails: ["thomas@supercenter.app"],
  sidebarHiddenShortcuts: [],
  historyRetentionDays: 90,
  contextMetadataEnabled: true,
  ambientContextEnabled: true,
  hipaaMode: false,
  crashDiagnosticsEnabled: true,
  analyticsEnabled: true,
  extendedTelemetryEnabled: false,
  localAPIEnabled: false,
  localAPIPort: 19222,
  localAPIRunning: false,
  autoLearnVocabularyEnabled: true,
  aiCommandsEnabled: true,
  aiCommandDefaultBotId: "claude-code",
  aiCommandDefaultFolder: "~/Code/resonant",
  aiCommandFolderBindings: [
    { id: "bind-1", folderPath: "~/Code/resonant", botId: "claude-code" },
    { id: "bind-2", folderPath: "~/Code/ops-agent", botId: "openclaw" },
  ],
  aiCommandReplyMode: "adaptive",
  // ?welcome in dev: a young vault with every welcome card showing.
  welcomeCardsDismissed: welcomeDemo ? [] : ["home", "vault", "folders", "companies", "people", "tags"],
};

let mockSmartLinks: SmartLinkDTO[] = [
  { id: "sl-1", trigger: "booking link", url: "https://cal.com/thomas", label: "Booking Link", isEnabled: true },
];

const mockWebhookSecrets = new Map<string, string>();
const mockWebhookHeaders = new Map<string, Record<string, string>>();
let mockCommandWebhooks: CommandWebhookDTO[] = [];
let mockPairingSession: { sessionId: string; nonce: string; preset: CommandWebhookPreset; callbackUrl: string; deepLinkUrl: string } | null = null;
let mockPendingPairing: { payload: CommandPairingPayload; secret?: string } | null = null;
let mockClipboardText = "";

const maskMockSecret = (secret: string | undefined): string | null => {
  const t = (secret ?? "").trim();
  if (!t) return null;
  if (t.length <= 8) return "••••";
  return `${t.slice(0, 4)}…${t.slice(-4)}`;
};

const hydrateMockWebhooks = (): CommandWebhookDTO[] =>
  mockCommandWebhooks.map((w) => {
    const sec = mockWebhookSecrets.get(w.id);
    const headerNames = Object.keys(mockWebhookHeaders.get(w.id) ?? {}).sort();
    return {
      ...w,
      extraHeaderNames: headerNames,
      hasSecret: Boolean(sec?.trim()),
      secretHint: maskMockSecret(sec),
    };
  });

const sanitizeRuleText = (raw: unknown, maxChars: number): string => {
  if (typeof raw !== "string") return "";
  return raw.replace(/[\r\n\t]+/g, " ").replace(/\s+/g, " ").trim().slice(0, maxChars);
};

const SURFACE_LABELS: Record<WritingStyleScope, string> = {
  chat: "Messages",
  email: "Email",
  other: "Everything else",
  app: "App",
};

const parseScope = (raw: unknown): WritingStyleScope | null => {
  if (raw === "chat" || raw === "email" || raw === "other" || raw === "app") return raw;
  return null;
};

const parseEnabled = (raw: unknown): boolean | null => {
  if (raw === undefined) return true;
  return typeof raw === "boolean" ? raw : null;
};

const parseOpeningCase = (raw: unknown): WritingOpeningCase => {
  if (raw === "lowercase" || raw === "sentence_case") return raw;
  return "default";
};

const parseTrailingPeriod = (raw: unknown): WritingTrailingPeriod => {
  if (raw === "omit" || raw === "always") return raw;
  return "default";
};

const parseAutoBullets = (raw: unknown): WritingAutoBullets =>
  raw === "off" ? "off" : "default";

const parsePolishLevel = (raw: unknown): "verbatim" | "clean" | "polished" | null => {
  if (raw === "verbatim" || raw === "clean" || raw === "polished") return raw;
  return null;
};

const mockRuleFields = (rec: Record<string, unknown>, enabled: boolean) => ({
  openingCase: parseOpeningCase(rec.openingCase),
  trailingPeriod: parseTrailingPeriod(rec.trailingPeriod),
  autoBullets: parseAutoBullets(rec.autoBullets),
  instruction: sanitizeRuleText(rec.instruction, 240),
  enabled,
});

/** What differs between an app rule and a surface rule; null for an app rule with nothing to match. */
const mockRuleTarget = (rec: Record<string, unknown>, scope: WritingStyleScope, index: number) => {
  if (scope !== "app") return { scope, appMatch: null, polishLevel: null, fallbackId: `surface-${scope}`, fallbackLabel: SURFACE_LABELS[scope] };
  const appMatch = sanitizeRuleText(rec.appMatch, 120);
  if (!appMatch) return null;
  return { scope, appMatch, polishLevel: parsePolishLevel(rec.polishLevel), fallbackId: `app-${index}`, fallbackLabel: appMatch };
};

const parseOneMockRule = (item: unknown, fallbackIndex: number): WritingStyleRule | null => {
  if (typeof item !== "object" || item === null) return null;
  const rec = Object.fromEntries(Object.entries(item));
  const scope = parseScope(rec.scope);
  const enabled = parseEnabled(rec.enabled);
  if (!scope || enabled === null) return null;
  const target = mockRuleTarget(rec, scope, fallbackIndex);
  if (!target) return null;
  const { fallbackId, fallbackLabel, ...fields } = target;
  return {
    id: sanitizeRuleText(rec.id, 80) || fallbackId,
    ...fields,
    label: sanitizeRuleText(rec.label, 80) || fallbackLabel,
    ...mockRuleFields(rec, enabled),
  };
};

const normalizeMockWritingStyleRules = (rawRules: unknown[]): WritingStyleRule[] => {
  const out: WritingStyleRule[] = [];
  const seenIds = new Set<string>();
  const seenSurfaces = new Set<WritingStyleScope>();
  for (const item of rawRules) {
    if (out.length >= 32) break;
    const rule = parseOneMockRule(item, out.length + 1);
    if (!rule || seenIds.has(rule.id)) continue;
    if (rule.scope !== "app" && seenSurfaces.has(rule.scope)) continue;
    if (rule.scope !== "app") seenSurfaces.add(rule.scope);
    seenIds.add(rule.id);
    out.push(rule);
  }
  return out;
};

let mockPersonalization: PersonalizationStatus = {
  disclosureLocalMemory: "Learned memory is stored on this Mac. Cloud cleanup can use structured writing preferences without sending raw correction snippets.",
  disclosureCloudExamples: "Corrections stay local by default. When enabled, cloud cleanup may send up to three prior correction snippets from this Mac with limited automatic redaction.",
  disclosureDeviceConsent: "This opt-in applies only to this Mac and is cleared when HIPAA Mode is enabled.",
  disclosureHipaaDisabled: "Unavailable while HIPAA Mode is on.",
  debugDiagnosticsAvailable: true,
  hipaaMode: false,
  cloudExamplesEnabled: false,
  effectiveCloudExamplesEnabled: false,
  eligibleTermsCount: 4,
  eligibleHabitsCount: 2,
  eligibleFormattingCount: 1,
  correctionEventsCount: 18,
  outcomeStatusText: "18 tracked deliveries",
  outcomesCoverageText: "16 / 18 (89%)",
  outcomesNoEditText: "14 / 16 (88%)",
  entities: [
    { id: "ent-1", value: "FluidAudio", type: "customTerm", scope: "global", confidence: 0.94, positiveCount: 6, negativeCount: 0, isUserPinned: true, isSuppressed: false, eligibility: "recognition_eligible" },
  ],
  formatPreferences: [
    { id: "fp-1", category: "list_style", scope: "email", preferredValue: "Bulleted", confidence: 0.85, positiveCount: 4, negativeCount: 0, isSuppressed: false, eligibility: "formatter_eligible" },
  ],
  styles: [
    { id: "st-1", scope: "chat", evidenceCount: 9, summary: "Lowercase greetings without trailing period" },
  ],
};

let mockTemplates: MeetingTemplateDTO[] = [
  { id: "default", name: "Standard notes", summary: "Topic sections and next steps.", iconName: "doc.text", isBuiltIn: true, sections: [{ id: "s1", title: "Topics", guidance: "Key themes", kind: "topics" }, { id: "s2", title: "Action Items", guidance: "Owners and dates", kind: "actionItems" }] },
  { id: "one_on_one", name: "1:1 check-in", summary: "Wins, blockers, and follow-ups.", iconName: "person.2", isBuiltIn: true, sections: [{ id: "s3", title: "Overview", guidance: "Mood & progress", kind: "overview" }] },
];

// Mirrors native semantics: clearing empties the index and bumps the workspace
// generation; resume/rebuild re-indexes the retained sources. Nil optionals are
// omitted (not null), as Swift's synthesized Encodable does.
const mockMemoryIndexed: Omit<MemoryStatus, "workspaceGeneration" | "lastReconciledAt"> = {
  state: "ready",
  schemaVersion: 1,
  extractorVersion: 1,
  countsBySourceType: { meeting: 12, dictation: 48, memo: 3, total: 63 },
  chunkCount: 410,
  mentionCount: 96,
  claimCounts: { total: 14, open: 6, drifting: 2, completed: 6 },
  coverageMode: "deterministic_only",
  dismissedCommitmentCount: 0,
};
let mockMemory: MemoryStatus = {
  ...mockMemoryIndexed,
  workspaceGeneration: 1,
  lastReconciledAt: new Date().toISOString(),
};

let mockExcluded: PrivacyExcludedApps = {
  excluded: [{ bundleId: "com.1password.1password", name: "1Password" }],
  runningApps: [{ bundleId: "com.tinyspeck.slackmacgap", name: "Slack" }],
};

let mockLocalSync: LocalSyncStatus = {
  enabled: true,
  isRunning: true,
  serviceName: "Resonant Mac (mac-dev-)",
  listeningPort: 51234,
  pairedDevices: [],
  activePairing: null,
  lastSyncedAt: null,
  lastSummary: null,
  lastError: null,
  pendingTranscriptions: 0,
  isTranscribingMobileAudio: false,
};

let mockAppleNotes: AppleNotesStatus = {
  enabled: false,
  folderName: "Resonant Meetings",
  accountName: "",
  includeTranscript: true,
  availableAccounts: ["iCloud", "On My Mac"],
  permissionStatus: "authorized",
  isSyncing: false,
  progressCompleted: 0,
  progressTotal: 0,
  syncedCount: 0,
  totalCount: MOCK_SNAPSHOT.counts.meeting,
  lastSyncedAt: null,
  lastSummary: null,
  lastError: null,
};
const mockAppleNotesSyncedIds = new Set<string>();

let mockVoiceStatus: VoiceProfileStatus = {
  hasVoiceProfile: false,
  isRecording: false,
  isSaving: false,
  level: 0,
  elapsed: 0,
  progress: 0,
  canStopAndSave: false,
  minimumDuration: 4,
  errorMessage: null,
  voiceprintCount: 0,
  isVaultCorrupt: false,
  learningEnabled: false,
  saveAudioEnabled: true,
  speakerModelReady: true,
  selectedInputDeviceAvailable: true,
};

// Onboarding scenarios for the browser preview (?view=onboarding&…):
//   onbStep=welcome|permissions|practice|done   onbPerms=missing|mic|granted
//   onbModel=ready|downloading|loading|error|missing
//   onbPractice=idle|recording|finishing|transcribed|delivered|already|failed|micfail|timeout|fn
// `platform=win` gives the Windows shape (mic only, Right Alt).
const onbQ = new URLSearchParams(location.search);
const onbWin = onbQ.get("platform") === "win";

function seedOnboarding(): OnboardingSnapshot {
  const step = (onbQ.get("onbStep") ?? "welcome") as OnboardingSnapshot["step"];
  const permsMode = onbQ.get("onbPerms") ?? "granted";
  const modelMode = onbQ.get("onbModel") ?? "ready";
  const practice = onbQ.get("onbPractice") ?? "idle";
  const micOk = permsMode !== "missing";
  const axOk = onbWin || permsMode === "granted";
  const snap: OnboardingSnapshot = {
    step,
    stepIndex: ["welcome", "permissions", "practice", "done"].indexOf(step),
    totalSteps: 4,
    triggerKey: onbWin ? "rightAlt" : "fn",
    triggerKeyLabel: onbWin ? "Right Alt" : "FN / Globe",
    triggerShortName: onbWin ? "Alt" : "fn",
    hotkeyMode: "hold",
    triggerOptions: onbWin
      ? [{ id: "rightAlt", label: "Right Alt" }, { id: "rightCtrl", label: "Right Ctrl" }, { id: "ctrlShiftSpace", label: "Ctrl + Shift + Space" }, { id: "f13", label: "F13" }]
      : [{ id: "fn", label: "FN / Globe" }, { id: "rightOption", label: "Right Option" }, { id: "custom:54", label: "Right Command" }],
    fnFallbackReason: practice === "fn" && !onbWin ? "FN is mapped to the emoji picker on this Mac, so presses may not reach Resonant." : null,
    selectedMic: "automatic",
    availableMics: onbWin && !micOk ? [] : mockMics,
    permissions: {
      microphone: micOk, microphoneNotDetermined: !micOk && !onbWin,
      accessibility: axOk, accessibilityPromptFired: false,
      inputMonitoring: onbWin, inputMonitoringPromptFired: false,
      allGranted: micOk && axOk && onbWin,
    },
    model: {
      id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3",
      ready: modelMode === "ready",
      isDownloading: modelMode === "downloading",
      progress: modelMode === "downloading" ? 0.42 : modelMode === "ready" ? 1 : 0,
      statusText: modelMode === "downloading" ? "Downloading Parakeet v3…" : modelMode === "loading" ? "Loading model…" : null,
      error: modelMode === "error" ? "The download was interrupted. Check your connection." : null,
    },
    isRecording: practice === "recording",
    isFinishingCapture: practice === "finishing",
    practiceOutcome: practice === "transcribed" || practice === "delivered" ? "transcribed" : practice === "already" ? "already_activated" : null,
    practicePreview: practice === "transcribed" || practice === "delivered" ? "Testing Resonant — this is much faster than typing." : null,
    deliveredAppName: practice === "delivered" ? "Notes" : null,
    failedAttempts: practice === "failed" || practice === "micfail" ? 2 : 0,
    lastFailureWasMicrophoneStart: practice === "micfail",
    skipReason: modelMode === "error" ? "model_error" : practice === "failed" || practice === "micfail" ? "attempt_failed" : practice === "timeout" ? "timeout" : null,
    canContinuePractice: false,
    showsMicrophonePicker: true,
    detectedAgentClients: ["Claude Code", "Cursor"],
    agentAccessEnabled: true,
  };
  return withOnboardingGate(snap);
}

/** The native gate (OnboardingPracticeGate / onboarding_gate): continue once resolved. */
function withOnboardingGate(snap: OnboardingSnapshot): OnboardingSnapshot {
  const resolved = snap.practiceOutcome !== null;
  return {
    ...snap,
    stepIndex: Math.max(0, ["welcome", "permissions", "practice", "done"].indexOf(snap.step)),
    canContinuePractice: resolved,
    showsMicrophonePicker: !resolved,
    skipReason: resolved ? null : snap.skipReason,
    permissions: { ...snap.permissions, allGranted: snap.permissions.microphone && snap.permissions.accessibility && snap.permissions.inputMonitoring },
  };
}

let mockOnboarding: OnboardingSnapshot = seedOnboarding();

function setOnboarding(next: OnboardingSnapshot) {
  mockOnboarding = withOnboardingGate(next);
  window.__resonantPush?.("onboarding.changed", mockOnboarding);
  return mockOnboarding;
}

// ── local speech models (FluidAudio 0.18) ───────────────────────────────
// Mirrors WebUIBridge+Models.swift. `?modelError` seeds a failed download so
// the error state can be designed; downloads run on a timer and push
// models.changed like the app does.

const MB = 1_000_000;
const sizeLabel = (bytes: number) => (bytes <= 0 ? "Built-in" : bytes >= 1_000 * MB ? `~${(bytes / (1_000 * MB)).toFixed(1)} GB` : `~${Math.round(bytes / MB)} MB`);
const LANGS_EN = ["en"];
// Language lists from the model cards: NVIDIA Parakeet v3 / Ultra (25), Qwen3 ASR (30).
const LANGS_EU_25 = ["bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "hr", "hu", "it", "lt", "lv", "mt", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "uk"];
const LANGS_QWEN_30 = ["ar", "cs", "da", "de", "el", "en", "es", "fa", "fi", "fil", "fr", "hi", "hu", "id", "it", "ja", "ko", "mk", "ms", "nl", "pl", "pt", "ro", "ru", "sv", "th", "tr", "vi", "yue", "zh"];
const LANGS_COHERE_14 = ["en", "es", "fr", "de", "it", "pt", "ja", "zh", "ko", "ar", "nl", "pl", "ru", "tr"];
const LANGS_COHERE_2_14 = ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"];

const dictationModel = (
  id: string,
  displayName: string,
  description: string,
  bytes: number,
  languages: string[],
  downloaded: boolean,
  url: string,
  maker: string
) => ({
  id, displayName, description, sizeBytes: bytes, sizeLabel: sizeLabel(bytes),
  isActive: false, isDownloaded: downloaded, isLoaded: false, isDownloading: false,
  downloadProgress: downloaded ? 1 : 0, statusText: null, error: null as string | null,
  modelUrl: url, supportedLanguageCount: languages.length, supportsAutoLanguage: languages.length > 1,
  maker, supportedLanguages: languages,
});

const mockModelError = new URLSearchParams(location.search).has("modelError");
const mockModelDownloading = new URLSearchParams(location.search).get("modelDownloading");

let mockModels: ModelsSnapshot = {
  activeDictationModelId: "parakeet-tdt-0.6b-v3",
  isDictationBusy: false,
  dictation: [
    dictationModel("parakeet-tdt-0.6b-v3", "Parakeet v3", "Best accuracy · 25 languages · Apple Neural Engine · ~500 MB", 500 * MB, LANGS_EU_25, true, "https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml", "nvidia"),
    dictationModel("parakeet-ultra-0.6b", "Parakeet Ultra", "Higher-accuracy Parakeet · 25 languages · Apple Neural Engine · ~630 MB", 630 * MB, LANGS_EU_25, true, "https://huggingface.co/FluidInference/parakeet-ultra-coreml", "nvidia"),
    dictationModel("parakeet-unified-en-1120", "Parakeet Unified (English)", "Best English streaming · transcribes while you speak · Apple Neural Engine", 650 * MB, LANGS_EN, false, "https://huggingface.co/FluidInference/parakeet-unified-en-coreml", "nvidia"),
    dictationModel("nemotron-streaming-en-1120", "Nemotron Streaming (Beta)", "English · transcribes while you speak · Apple Neural Engine", 650 * MB, LANGS_EN, false, "https://huggingface.co/FluidInference/nemotron-streaming-coreml", "nvidia"),
    dictationModel("nemotron-unified-multilingual-int8", "Nemotron Unified (Beta)", "25 European languages · transcribes while you speak · Apple Neural Engine", 650 * MB, LANGS_EU_25, false, "https://huggingface.co/FluidInference/nemotron-unified-coreml", "nvidia"),
    dictationModel("bark-3.0-clean", "Bark 3.0 Clean (Beta)", "Fast clean English · drops fillers & false starts · Apple Neural Engine · ~440 MB", 440 * MB, LANGS_EN, false, "https://huggingface.co/FluidInference/bark-3.0-coreml", "fluid"),
    dictationModel("nemotron-3.5-transcribe-lite", "Nemotron 3.5 Lite (Beta)", "Ultra-fast English · 40 ms word timings · ~1.3 GB", 1_300 * MB, LANGS_EN, false, "https://huggingface.co/FluidInference/nemotron-3.5-transcribe-lite-coreml", "nvidia"),
    dictationModel("qwen3-asr-0.6b", "Qwen3 ASR", "30 languages · Apple Neural Engine · ~1.7 GB", 1_750 * MB, LANGS_QWEN_30, false, "https://huggingface.co/FluidInference/qwen3-asr-0.6b-coreml", "qwen"),
    dictationModel("cohere-transcribe-q8", "Cohere Transcribe (Beta)", "14 languages · ANE · ~2 GB", 2_000 * MB, LANGS_COHERE_14, false, "https://huggingface.co/FluidInference/cohere-transcribe-coreml", "cohere"),
    dictationModel("cohere-transcribe-2-nano-q8", "Cohere Transcribe 2 Nano", "14 languages · auto-detect · 10 ms timings · Metal GPU · ~530 MB", 528 * MB, LANGS_COHERE_2_14, false, "https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano", "cohere"),
    dictationModel("cohere-transcribe-2-nano-ane", "Cohere Transcribe 2 Nano (ANE)", "14 languages · auto-detect · Neural Engine · low RAM · ~585 MB", 585 * MB, LANGS_COHERE_2_14, false, "https://huggingface.co/FluidInference/cohere-transcribe-2.0-nano-coreml", "cohere"),
    dictationModel("cohere-transcribe-2-q8", "Cohere Transcribe 2", "14 languages · auto-detect · 10 ms timings · Metal GPU · ~2.4 GB", 2_352 * MB, LANGS_COHERE_2_14, false, "https://huggingface.co/CohereLabs/cohere-transcribe-2.0", "cohere"),
  ].map((m) => (m.id === "parakeet-tdt-0.6b-v3" ? { ...m, isActive: true, isLoaded: true } : m))
    // ?modelDownloading=<id> shows that model mid-download.
    .map((m) => (m.id === mockModelDownloading ? { ...m, isDownloading: true, downloadProgress: 0.13, statusText: "Downloading local model…" } : m)),
  activeMeetingBackendId: "parakeet",
  isMeetingRecording: false,
  isMeetingDownloading: false,
  meeting: [
    { id: "parakeet", displayName: "Parakeet TDT v3", description: "Best latency (~5 s captions). Shares weights with dictation.", sizeLabel: "~500 MB", isActive: true, isDefault: true, isDownloaded: true, isDownloading: false, downloadProgress: 1, sharesMemory: true, unavailableReason: null, note: null, error: null, maker: "nvidia", supportedLanguages: LANGS_EU_25 },
    { id: "parakeetUltra", displayName: "Parakeet Ultra", description: "Higher accuracy across English and 25 languages at Parakeet speed.", sizeLabel: "~630 MB", isActive: false, isDefault: false, isDownloaded: true, isDownloading: false, downloadProgress: 1, sharesMemory: false, unavailableReason: null, note: null, error: null, maker: "nvidia", supportedLanguages: LANGS_EU_25 },
    { id: "nemotron35Lite", displayName: "Nemotron 3.5 Transcribe Lite", description: "Ultra-fast English with 40 ms word timings on Apple Silicon.", sizeLabel: "~1.3 GB", isActive: false, isDefault: false, isDownloaded: false, isDownloading: false, downloadProgress: 0, sharesMemory: false, unavailableReason: null, note: null, error: null, maker: "nvidia", supportedLanguages: LANGS_EN },
    { id: "qwen3", displayName: "Qwen3 ASR", description: "30 languages with strong multilingual accuracy (~7 s caption lag).", sizeLabel: "~1.7 GB", isActive: false, isDefault: false, isDownloaded: false, isDownloading: false, downloadProgress: 0, sharesMemory: false, unavailableReason: null, note: null, error: null, maker: "qwen", supportedLanguages: LANGS_QWEN_30 },
    { id: "cohere", displayName: "Cohere Transcribe", description: "14 languages with highest local accuracy on supported languages.", sizeLabel: "~2 GB", isActive: false, isDefault: false, isDownloaded: false, isDownloading: false, downloadProgress: 0, sharesMemory: false, unavailableReason: null, note: "Uses your macOS system locale (falls back to English when unsupported).", error: null, maker: "cohere", supportedLanguages: LANGS_COHERE_14 },
    { id: "cohere2Nano", displayName: "Cohere Transcribe 2 Nano", description: "Fast 450M multilingual model with auto-detect and word timings across 14 languages.", sizeLabel: "~530 MB", isActive: false, isDefault: false, isDownloaded: false, isDownloading: false, downloadProgress: 0, sharesMemory: false, unavailableReason: null, note: null, error: null, maker: "cohere", supportedLanguages: LANGS_COHERE_2_14 },
    { id: "cohere2NanoANE", displayName: "Cohere Transcribe 2 Nano (ANE)", description: "14 languages with auto-detect and 10 ms word timings in ~60 MB RAM on Neural Engine.", sizeLabel: "~585 MB", isActive: false, isDefault: false, isDownloaded: false, isDownloading: false, downloadProgress: 0, sharesMemory: false, unavailableReason: null, note: null, error: null, maker: "cohere", supportedLanguages: LANGS_COHERE_2_14 },
    { id: "cohere2", displayName: "Cohere Transcribe 2", description: "Highest-accuracy 2B Cohere model with auto-detect and word timings across 14 languages.", sizeLabel: "~2.4 GB", isActive: false, isDefault: false, isDownloaded: false, isDownloading: false, downloadProgress: 0, sharesMemory: false, unavailableReason: null, note: null, error: null, maker: "cohere", supportedLanguages: LANGS_COHERE_2_14 },
  ],
  speakers: [
    { id: "room", displayName: "Room speaker model", description: "Separates speakers live during in-person Room Mode meetings.", sizeLabel: "~40 MB", isDownloaded: true, isDownloading: false, downloadProgress: 1, error: null },
    { id: "recording", displayName: "Call & recording speaker model", description: "NVIDIA Nemotron 3. Separates up to 8 speakers on calls and imported recordings.", sizeLabel: "~190 MB", isDownloaded: false, isDownloading: false, downloadProgress: 0, error: mockModelError ? "The download stopped (network connection lost)." : null },
    { id: "offline", displayName: "Enhanced speaker & voice recognition", description: "Pyannote + WeSpeaker VBx. Unlimited speakers and eliminates long-call drift on Zoom, Teams, Meet, and imported audio.", sizeLabel: "~50 MB", isDownloaded: false, isDownloading: false, downloadProgress: 0, error: null },
  ],
};

function pushModels(next: ModelsSnapshot) {
  mockModels = next;
  window.__resonantPush?.("models.changed", mockModels);
}

/** Runs a fake download, pushing progress like the app does. */
async function simulateDownload(onStep: (progress: number, phase: "download" | "load") => void, onDone: () => void) {
  const steps = 16;
  for (let i = 1; i <= steps; i++) {
    await new Promise((r) => setTimeout(r, Number(new URLSearchParams(location.search).get("slow") ?? 260)));
    onStep(Math.min(1, i / steps), i >= steps - 2 ? "load" : "download");
  }
  onDone();
}

function mockModelsCall(method: string, id: string): ModelsSnapshot {
  const m = mockModels;
  switch (method) {
    case "models.selectDictation": {
      if (m.isDictationBusy) throw new Error("Wait for the current model download to finish before switching.");
      pushModels({
        ...m,
        activeDictationModelId: id,
        dictation: m.dictation.map((d) => ({ ...d, isActive: d.id === id, isLoaded: d.id === id && d.isDownloaded, error: null })),
      });
      return mockModels;
    }
    case "models.downloadDictation": {
      if (m.isDictationBusy) throw new Error("Another speech model is already downloading.");
      const patch = (fn: (d: ModelsSnapshot["dictation"][number]) => Partial<ModelsSnapshot["dictation"][number]>, busy: boolean) =>
        pushModels({ ...mockModels, isDictationBusy: busy, dictation: mockModels.dictation.map((d) => (d.id === id ? { ...d, ...fn(d) } : d)) });
      mockModels = {
        ...m,
        activeDictationModelId: id,
        isDictationBusy: true,
        dictation: m.dictation.map((d) => ({ ...d, isActive: d.id === id, isLoaded: false, error: null, ...(d.id === id ? { isDownloading: true, downloadProgress: 0, statusText: "Starting download…" } : {}) })),
      };
      void simulateDownload(
        (p, phase) => patch((d) => ({
          downloadProgress: p,
          statusText: phase === "load" ? "Loading into memory…" : `Downloading · ${Math.round((d.sizeBytes * p) / MB).toLocaleString()} of ${Math.round(d.sizeBytes / MB).toLocaleString()} MB`,
        }), true),
        () => patch(() => ({ isDownloading: false, isDownloaded: true, isLoaded: true, downloadProgress: 1, statusText: null }), false),
      );
      return mockModels;
    }
    case "models.deleteDictation": {
      if (m.isDictationBusy) throw new Error("Wait for the current model download to finish before removing files.");
      pushModels({ ...m, dictation: m.dictation.map((d) => (d.id === id ? { ...d, isDownloaded: false, isLoaded: false, downloadProgress: 0 } : d)) });
      return mockModels;
    }
    case "models.selectMeeting": {
      if (m.isMeetingRecording) throw new Error("Stop the current meeting recording before switching transcription models.");
      if (m.isMeetingDownloading) throw new Error("Wait for the current meeting model download to finish.");
      pushModels({ ...m, activeMeetingBackendId: id, meeting: m.meeting.map((x) => ({ ...x, isActive: x.id === id, error: null })) });
      return mockModels;
    }
    case "models.downloadMeeting": {
      if (m.isMeetingDownloading) throw new Error("Another meeting model is already downloading.");
      const patch = (fields: Partial<ModelsSnapshot["meeting"][number]>, busy: boolean) =>
        pushModels({ ...mockModels, isMeetingDownloading: busy, meeting: mockModels.meeting.map((x) => (x.id === id ? { ...x, ...fields } : x)) });
      mockModels = { ...m, isMeetingDownloading: true, meeting: m.meeting.map((x) => (x.id === id ? { ...x, isDownloading: true, downloadProgress: 0, error: null } : x)) };
      void simulateDownload((p) => patch({ downloadProgress: p }, true), () => patch({ isDownloading: false, isDownloaded: true, downloadProgress: 1 }, false));
      return mockModels;
    }
    case "models.downloadSpeaker": {
      const patch = (fields: Partial<ModelsSnapshot["speakers"][number]>) =>
        pushModels({ ...mockModels, speakers: mockModels.speakers.map((x) => (x.id === id ? { ...x, ...fields } : x)) });
      mockModels = { ...m, speakers: m.speakers.map((x) => (x.id === id ? { ...x, isDownloading: true, downloadProgress: 0, error: null } : x)) };
      void simulateDownload((p) => patch({ downloadProgress: p }), () => patch({ isDownloading: false, isDownloaded: true, downloadProgress: 1 }));
      return mockModels;
    }
    case "models.ensureSpeakers": {
      pushModels({
        ...m,
        speakers: m.speakers.map((x) => ({ ...x, isDownloading: false, isDownloaded: true, downloadProgress: 1, error: null })),
      });
      return mockModels;
    }
    default:
      return m;
  }
}

let mockDictionary: DictionaryEntry[] = [
  { id: "d1", spoken: "resonant", written: "Resonant", autoLearned: false },
  { id: "d2", spoken: "super center", written: "Supercenter", autoLearned: false },
  { id: "d3", spoken: "parakeet", written: "Parakeet", autoLearned: true },
];

// Mock sign-in: code 123456 works, password "wrong" fails, new@… needs verification.
async function mockAuth(method: string, p: Record<string, string>): Promise<unknown> {
  await new Promise((r) => setTimeout(r, 300));
  switch (method) {
    case "auth.providers": return [{ id: "google", title: "Google" }, { id: "github", title: "GitHub" }, { id: "apple", title: "Apple" }];
    case "auth.state": return { signedIn: false };
    case "auth.oauth": await new Promise((r) => setTimeout(r, 1500)); return { status: "signedIn" };
    case "auth.sendCode": case "auth.resendVerification": return { status: p.email?.includes("@") ? (method === "auth.sendCode" ? "codeSent" : "sent") : "cancelled" };
    case "auth.verifyCode": case "auth.verifyEmail":
      if (p.code !== "123456") throw new Error("That code isn’t right or has expired. Check the latest email, or send a new code.");
      return { status: "signedIn" };
    case "auth.password":
      if (p.password === "wrong") throw new Error("That email and password don’t match. Try again, or use an emailed code.");
      return { status: p.email?.startsWith("new") ? "verifyEmail" : "signedIn" };
  }
  return { ok: true };
}

// ── AI & Processing ─────────────────────────────────────────────────────
// Mirrors AIEngineResolver.resolve and AIEngineService.testConfiguration so
// the Settings page and Ask behave like the app. Query flags for states:
//   ?aiApple=0   Apple Intelligence unavailable on this Mac
//   ?aiLocal=1   Ollama already running with models
//   ?aiCli=0     no Claude Code / Codex CLI on PATH (aiCli=claude|codex: only that one)
//   ?aiKey=1     a BYOK key is already saved
//   ?aiMode=byok etc. start in that mode; ?aiCliAuto=1 opts the CLI into Auto

const BYOK_META: Record<AIBYOKProvider, { name: string; model: string; base: string }> = {
  anthropic: { name: "Anthropic", model: "claude-sonnet-4-5", base: "https://api.anthropic.com/v1/messages" },
  openai: { name: "OpenAI", model: "gpt-4.1-mini", base: "https://api.openai.com/v1" },
  gemini: { name: "Google Gemini", model: "gemini-2.5-flash", base: "https://generativelanguage.googleapis.com/v1beta/openai" },
  openrouter: { name: "OpenRouter", model: "anthropic/claude-sonnet-4.5", base: "https://openrouter.ai/api/v1" },
  custom: { name: "Custom (OpenAI-compatible)", model: "", base: "" },
};
const LOCAL_META = {
  ollama: { name: "Ollama", url: "http://127.0.0.1:11434/v1", model: "llama3.2", models: ["llama3.2", "qwen2.5:7b", "gemma3:4b", "mistral-nemo"] },
  lm_studio: { name: "LM Studio", url: "http://127.0.0.1:1234/v1", model: "local-model", models: ["qwen2.5-7b-instruct", "llama-3.2-3b-instruct"] },
  custom: { name: "Custom (OpenAI-compatible)", url: "http://127.0.0.1:8080/v1", model: "local-model", models: ["local-model"] },
} as const;
const ALL_CLIS = [
  { id: "claude", name: "Claude Code", path: "/Users/example/.local/bin/claude" },
  { id: "codex", name: "Codex CLI", path: "/opt/homebrew/bin/codex" },
  { id: "gemini", name: "Gemini CLI", path: "/opt/homebrew/bin/gemini" },
];
const aiQ = new URLSearchParams(location.search);
const aiCliFlag = aiQ.get("aiCli");
const mockAI = {
  mode: (aiQ.get("aiMode") ?? "auto") as AIStatus["mode"],
  dictationCleanupEnabled: true,
  useCLIInAuto: aiQ.get("aiCliAuto") !== "0",
  appleAvailable: aiQ.get("aiApple") !== "0",
  appleReason: "Turn on Apple Intelligence in System Settings › Apple Intelligence & Siri.",
  byokProvider: "anthropic" as AIBYOKProvider,
  byokModel: "",
  byokBaseUrl: "",
  byokKeys: {
    anthropic: aiQ.get("aiKey") === "1" ? "sk-ant-api03-demo-7Fq2" : "",
    openai: "",
    gemini: "",
    openrouter: "",
    custom: "",
  } as Record<AIBYOKProvider, string>,
  localPreset: "ollama" as keyof typeof LOCAL_META,
  localUrl: LOCAL_META.ollama.url as string,
  localModel: "",
  localKey: "",
  // Ollama "starts" the first time you test or refresh, so the resolution visibly moves.
  localRunning: aiQ.get("aiLocal") === "1",
  preferredCLI: "auto" as AIStatus["cli"]["preferred"],
  clis: aiCliFlag === "0"
    ? []
    : aiCliFlag && ["claude", "codex", "gemini"].includes(aiCliFlag)
      ? ALL_CLIS.filter((c) => c.id === aiCliFlag)
      : ALL_CLIS,
};
const maskKey = (k: string) => { const t = k.trim(); return !t ? null : t.length <= 8 ? "••••" : `${t.slice(0, 4)}…${t.slice(-4)}`; };
function isAllowedMockEndpointURL(raw: string): boolean {
  const t = raw.trim();
  if (!t) return false;
  try {
    const u = new URL(t);
    if (u.username || u.password || u.search || u.hash) return false;
    const host = u.hostname.toLowerCase();
    if (host === "localhost" || host === "127.0.0.1" || host === "::1" || host === "[::1]") {
      return u.protocol === "http:" || u.protocol === "https:";
    }
    return u.protocol === "https:";
  } catch {
    return false;
  }
}
function endpointOrigin(raw: string): string | null {
  if (!isAllowedMockEndpointURL(raw)) return null;
  const u = new URL(raw.trim());
  const port = u.port || (u.protocol === "https:" ? "443" : "80");
  return `${u.protocol}//${u.hostname.toLowerCase()}:${port}`;
}

function mockSelectedCLI() {
  const d = mockAI.clis;
  if (mockAI.preferredCLI === "auto") {
    for (const id of ["claude", "codex", "gemini"]) {
      const hit = d.find((c) => c.id === id);
      if (hit) return hit;
    }
    return d[0] ?? null;
  }
  return d.find((c) => c.id === mockAI.preferredCLI) ?? null;
}
const mockLocalModels = () => (mockAI.localRunning ? [...LOCAL_META[mockAI.localPreset].models] : []);

function mockResolve(task: "dictation" | "meetings"): AIEngineResolution {
  const byok = (): AIEngineResolution => {
    const meta = BYOK_META[mockAI.byokProvider];
    const model = mockAI.byokModel.trim() || meta.model;
    return { engineId: "byok", label: `${meta.name}${model ? ` · ${model}` : ""}`, detail: "Runs directly from your Mac using your Keychain-stored API key." };
  };
  const local = (): AIEngineResolution => {
    const meta = LOCAL_META[mockAI.localPreset];
    const model = mockAI.localModel.trim() || mockLocalModels()[0] || meta.model;
    return { engineId: "local_ai", label: `${meta.name}${model ? ` · ${model}` : ""}`, detail: `Connected to your local OpenAI-compatible runtime at ${mockAI.localUrl}.` };
  };
  const cli = (c: { name: string }): AIEngineResolution => ({ engineId: "cli", label: `${c.name} (Subscription)`, detail: `Uses your signed-in local ${c.name} CLI in zero-tool single-turn mode.` });
  const apple = (detail = "Runs natively on this Mac via Apple Foundation Models."): AIEngineResolution => ({ engineId: "apple", label: "Apple Intelligence (On-device)", detail });
  const offline = (detail: string): AIEngineResolution => ({ engineId: "offline", label: "Built-in offline", detail });
  const fallback = (detail: string) => (mockAI.appleAvailable ? apple(detail) : offline(detail));
  const byokKey = mockAI.byokKeys[mockAI.byokProvider];
  const byokConfigured = !!byokKey.trim() && (mockAI.byokProvider !== "custom" || isAllowedMockEndpointURL(mockAI.byokBaseUrl));

  switch (mockAI.mode) {
    case "offline": return offline("Deterministic on-device punctuation and keyword/citation Q&A.");
    case "auto": {
      if (byokConfigured) return byok();
      if (mockAI.localRunning) return local();
      const c = mockSelectedCLI();
      if (task !== "dictation" && mockAI.useCLIInAuto && c) return cli(c);
      if (mockAI.appleAvailable) return apple();
      return offline(mockAI.appleReason);
    }
    case "byok": return byokConfigured ? byok() : fallback(`Add a ${BYOK_META[mockAI.byokProvider].name} API key to enable BYOK — falling back for now.`);
    case "local_ai": return mockAI.localRunning ? local() : fallback(`Local AI server unreachable at ${mockAI.localUrl} — check Ollama or LM Studio.`);
    case "cli": {
      if (task === "dictation") return fallback("Subscription CLIs are reserved for Meetings & Ask so dictation stays instant.");
      const c = mockSelectedCLI();
      return c ? cli(c) : fallback("Selected subscription CLI not found — using built-in fallback for now.");
    }
    case "apple": return mockAI.appleAvailable ? apple() : offline(mockAI.appleReason);
  }
}

function mockAIStatus(): AIStatus {
  const meta = BYOK_META[mockAI.byokProvider];
  const byokKey = mockAI.byokKeys[mockAI.byokProvider];
  return {
    mode: mockAI.mode,
    dictationCleanupEnabled: mockAI.dictationCleanupEnabled,
    useCLIInAuto: mockAI.useCLIInAuto,
    resolvedDictation: mockResolve("dictation"),
    resolvedMeetings: mockResolve("meetings"),
    appleIntelligence: mockAI.appleAvailable ? { available: true } : { available: false, reason: mockAI.appleReason },
    byok: { provider: mockAI.byokProvider, model: mockAI.byokModel, defaultModel: meta.model, baseUrl: mockAI.byokBaseUrl, hasKey: !!byokKey.trim(), keyHint: maskKey(byokKey) },
    localAI: { preset: mockAI.localPreset, endpointUrl: mockAI.localUrl, model: mockAI.localModel, hasKey: !!mockAI.localKey.trim(), keyHint: maskKey(mockAI.localKey), reachable: mockAI.localRunning, detectedModels: mockLocalModels() },
    cli: { preferred: mockAI.preferredCLI, detected: mockAI.clis.map((c) => ({ ...c })) },
  };
}

async function mockAICall(method: string, params: unknown): Promise<unknown> {
  await new Promise((r) => setTimeout(r, 80));
  switch (method) {
    case "ai.status": return mockAIStatus();
    case "ai.update": {
      const p = (params ?? {}) as AIUpdate;
      if (p.mode) mockAI.mode = p.mode;
      if (p.dictationCleanupEnabled != null) mockAI.dictationCleanupEnabled = p.dictationCleanupEnabled;
      if (p.useCLIInAuto != null) mockAI.useCLIInAuto = p.useCLIInAuto;
      if (p.byokProvider) mockAI.byokProvider = p.byokProvider;
      if (p.byokModel != null) mockAI.byokModel = p.byokModel.trim();
      if (p.byokBaseUrl != null) {
        const t = p.byokBaseUrl.trim();
        if (t && !isAllowedMockEndpointURL(t)) throw new Error("Enter an HTTPS URL (or localhost http:// for a local endpoint).");
        const prevOrigin = endpointOrigin(mockAI.byokBaseUrl);
        const nextOrigin = t ? endpointOrigin(t) : null;
        mockAI.byokBaseUrl = t;
        if (prevOrigin !== nextOrigin && !p.byokApiKey) mockAI.byokKeys.custom = "";
      }
      if (p.byokApiKey?.trim()) mockAI.byokKeys[mockAI.byokProvider] = p.byokApiKey.trim();
      const prevLocalOrigin = endpointOrigin(mockAI.localUrl);
      if (p.localAIPreset) {
        mockAI.localPreset = p.localAIPreset;
        if (p.localAIEndpointUrl == null) mockAI.localUrl = LOCAL_META[p.localAIPreset].url;
      }
      if (p.localAIEndpointUrl != null) {
        const t = p.localAIEndpointUrl.trim();
        if (!isAllowedMockEndpointURL(t)) throw new Error("Local AI requires http://localhost (127.0.0.1) or an https:// URL.");
        mockAI.localUrl = t;
      }
      if (prevLocalOrigin !== endpointOrigin(mockAI.localUrl) && !p.localAIApiKey) {
        mockAI.localKey = "";
      }
      if (p.localAIModel != null) mockAI.localModel = p.localAIModel.trim();
      if (p.localAIApiKey?.trim()) mockAI.localKey = p.localAIApiKey.trim();
      if (p.preferredCLI) mockAI.preferredCLI = p.preferredCLI;
      return mockAIStatus();
    }
    case "ai.clearKey": {
      const t = (params as { target: string }).target;
      if (t === "byok") mockAI.byokKeys[mockAI.byokProvider] = "";
      else if (t === "local_ai") mockAI.localKey = "";
      else throw new Error(`Unknown key target ${t}`);
      return mockAIStatus();
    }
    case "ai.test": {
      const started = performance.now();
      const fail = (message: string): AITestResult => ({ ok: false, engine: "", latencyMs: 0, models: [], message });
      const done = (engine: string, message: string, wait: number): Promise<AITestResult> =>
        new Promise((r) => setTimeout(() => r({ ok: true, engine, latencyMs: Math.round(performance.now() - started), models: mockLocalModels(), message }), wait));
      const target = mockAI.mode === "auto" ? mockResolve("meetings").engineId : mockAI.mode;
      // Testing Local AI "finds" Ollama running, like starting the app.
      if (target === "local_ai" || mockAI.mode === "local_ai") {
        mockAI.localRunning = true;
        const n = mockLocalModels().length;
        return done(LOCAL_META[mockAI.localPreset].name, `Connected — ${n} local model(s) ready.`, 140);
      }
      if (target === "byok") {
        const byokKey = mockAI.byokKeys[mockAI.byokProvider];
        if (!byokKey.trim()) return fail(`Add a ${BYOK_META[mockAI.byokProvider].name} API key first.`);
        const meta = BYOK_META[mockAI.byokProvider];
        const model = mockAI.byokModel.trim() || meta.model || "model";
        return done(`${meta.name} · ${model}`, `${meta.name} key verified (${model}).`, 420);
      }
      if (target === "cli") {
        const c = mockSelectedCLI();
        if (!c) return fail("No supported subscription CLI (Claude Code, Codex CLI, or Gemini CLI) was found.");
        return done(`${c.name} (Subscription)`, `${c.name} responded cleanly in isolated single-turn mode.`, 900);
      }
      if (target === "apple") {
        if (!mockAI.appleAvailable) return fail(mockAI.appleReason);
        return done("Apple Intelligence (On-device)", "Apple Intelligence is ready on this Mac.", 180);
      }
      return done("Built-in offline", "Built-in deterministic offline formatting and citation Q&A are active.", 20);
    }
    default:
      throw new Error(`Unknown AI method ${method}`);
  }
}

let mockAskRecipes: AskRecipe[] = [
  { id: "whatDidIMiss", title: "Quick Recap", prompt: "What did I miss? Summarize the main updates and decisions so far.", isBuiltIn: true },
  { id: "summarizeKeyDecisions", title: "Key Decisions", prompt: "List every clear decision reached in this meeting and its owner.", isBuiltIn: true },
  { id: "extractActionItems", title: "Action Items", prompt: "Extract every action item, owner, and deadline mentioned.", isBuiltIn: true },
  { id: "objectionsAndRisks", title: "Risks & Blockers", prompt: "Highlight blockers, open questions, and risks raised in this meeting.", isBuiltIn: true },
];
const mockEnhancedEngineByMeeting: Record<string, string> = {};

/** Saved-meeting Ask: grounded answers with citations from mockMeetingDetail's transcript. */
function mockAsk(p: { question?: string; recipe?: string; meetingId?: string }): AskAnswer {
  const customTpl = p.recipe ? mockAskRecipes.find((r) => r.id === p.recipe) : undefined;
  const engine = mockAI.mode === "offline" ? "On-device" : (() => {
    const r = mockResolve("meetings");
    return r.engineId === "offline" ? "On-device" : r.label;
  })();
  const ql = (p.question ?? "").toLowerCase();
  const kind = p.recipe ?? (/(action|todo|to-do|owner|follow)/.test(ql) ? (/(email|mail)/.test(ql) ? "draftFollowUpEmail" : "extractActionItems")
    : /(risk|block|concern|objection)/.test(ql) ? "objectionsAndRisks"
    : /(decid|decision|agree)/.test(ql) ? "summarizeKeyDecisions" : "freeform");
  const C = {
    meter: { seconds: 30, speaker: "Nik", excerpt: "Ship the level meter before the first dictation. People don't trust a silent mic." },
    third: { seconds: 12, speaker: "You", excerpt: "We lose about a third of people at the microphone step." },
    draft: { seconds: 95, speaker: "You", excerpt: "I will send the onboarding draft to Sara by Friday." },
    risk: { seconds: 140, speaker: "Sara", excerpt: "The risk is people quitting at the microphone step." },
  };
  switch (kind) {
    case "summarizeKeyDecisions":
      return { question: "Key Decisions", answer: "• Ship a live level meter before the first dictation [0:30]\n• Keep the microphone permission step, but rewrite its copy [2:20]", citations: [C.meter, C.risk], engine };
    case "extractActionItems":
      return { question: "Action Items", answer: "• You: send the onboarding draft to Sara by Friday [1:35]\n• Nik: add the live level meter before the first dictation [0:30]", citations: [C.draft, C.meter], engine };
    case "draftFollowUpEmail":
      return { question: "Follow-up Email", answer: "Subject: Onboarding — mic step next steps\n\nHi Sara, Nik,\n\nThanks for today. We agreed the drop-off sits at the microphone step (about a third of people) [0:12]. Nik will ship a live level meter before the first dictation [0:30], and I’ll send you the onboarding draft by Friday [1:35].\n\nBest,\nThomas", citations: [C.third, C.meter, C.draft], engine };
    case "objectionsAndRisks":
      return { question: "Risks & Blockers", answer: "The main risk is people quitting at the microphone step [2:20]; a third of people already drop there [0:12]. No blockers were named.", citations: [C.risk, C.third], engine };
    case "whatDidIMiss":
      return { question: "Quick Recap", answer: "Nik and Sara agreed the drop-off is the microphone step. Sara flagged people quitting there as the main risk.", citations: [C.risk], engine };
    default:
      return { question: p.question || customTpl?.title || "Question", answer: "The team traced the onboarding drop-off to the microphone step [0:12]. Nik’s fix is a live level meter before the first dictation, since people don’t trust a silent mic [0:30].", citations: [C.third, C.meter], engine };
  }
}

export async function mock(method: string, params: unknown): Promise<unknown> {
  if (method.startsWith("auth.")) return mockAuth(method, (params ?? {}) as Record<string, string>);
  if (method.startsWith("ai.")) return mockAICall(method, params);
  if (method.startsWith("org.")) {
    const r = mockOrgApply(method, params as Record<string, unknown>);
    queueMicrotask(() => window.__resonantPush?.("feed.changed", null));
    return r;
  }
  if (method.startsWith("models.")) {
    await new Promise((r) => setTimeout(r, 60));
    return method === "models.list" ? mockModels : mockModelsCall(method, String((params as { id?: string } | undefined)?.id ?? ""));
  }
  if (method.startsWith("mcp.remote")) {
    await new Promise((r) => setTimeout(r, 60));
    return mockRemoteMcpCall(method, params, Boolean(mockFullSettings.hipaaMode));
  }
  switch (method) {
    case "home.snapshot":
      return mockOrganize();
    case "item.delete": {
      const p = params as { id: string };
      mockDeletedIds.add(p.id);
      queueMicrotask(() => window.__resonantPush?.("feed.changed", null));
      return { ok: true };
    }
    case "clipboard.write": {
      const p = params as { text: string };
      mockClipboardText = p.text;
      navigator.clipboard?.writeText?.(p.text).catch(() => undefined);
      return { ok: true };
    }
    case "clipboard.read": {
      return { text: mockClipboardText || null };
    }
    case "meetings.today":
    case "meetings.record":
    case "meetings.stop":
    case "meetings.dismiss":
      if (method === "meetings.stop") {
        mockLive.recordingOverride = false;
        mockLive.continuingId = null;
      }
      return mockMeetings();
    case "meetings.setEventHidden": {
      const id =
        typeof params === "object" && params !== null && "eventId" in params && typeof params.eventId === "string"
          ? params.eventId.trim()
          : "";
      const hidden =
        typeof params === "object" && params !== null && "hidden" in params && params.hidden === true;
      if (id) {
        if (hidden) mockHiddenEventIds.add(id);
        else mockHiddenEventIds.delete(id);
      }
      queueMicrotask(() => window.__resonantPush?.("meeting.changed", null));
      return mockMeetings();
    }
    case "meetings.joinAndRecord":
      mockLive.recordingOverride = true;
      return mockMeetings();
    case "meetings.continue":
      mockLive.recordingOverride = true;
      mockLive.continuingId = (params as { meetingId?: string })?.meetingId ?? null;
      queueMicrotask(() => window.__resonantPush?.("meeting.changed", null));
      return mockMeetings();
    case "ui.setSidebarPrefs": {
      const p = (params ?? {}) as { collapsedSections?: string[]; hiddenShortcuts?: string[] };
      if (p.collapsedSections) mockOrg.sidebarCollapsedSections = p.collapsedSections;
      if (p.hiddenShortcuts) {
        mockOrg.sidebarHiddenShortcuts = p.hiddenShortcuts.filter((k) => k !== "home");
        mockFullSettings = { ...mockFullSettings, sidebarHiddenShortcuts: mockOrg.sidebarHiddenShortcuts };
      }
      return { ok: true };
    }
    case "meetings.fileSaved": {
      const p = (params ?? {}) as { meetingId?: string; folderId?: string | null; newFolderName?: string; dismiss?: boolean; createRuleCompanyId?: string };
      const id = p.meetingId ?? "2";
      if (p.dismiss) mockOrg.dismissedFiling.add(id);
      else if (p.newFolderName) {
        const res = mockOrgApply("org.createFolder", { name: p.newFolderName, itemId: id }) as { folderId?: string };
        mockOrg.dismissedFiling.add(id);
        if (p.createRuleCompanyId && res.folderId) mockOrgApply("org.setEntityRule", { kind: "company", value: p.createRuleCompanyId, folderId: res.folderId });
      } else if (p.folderId) {
        mockOrgApply("org.addToFolder", { folderId: p.folderId, itemId: id });
        mockOrg.dismissedFiling.add(id);
        if (p.createRuleCompanyId) mockOrgApply("org.setEntityRule", { kind: "company", value: p.createRuleCompanyId, folderId: p.folderId });
      } else if (p.createRuleCompanyId) {
        const existing = mockOrg.folders.find((f) => f.itemIDs.includes(id));
        if (existing) mockOrgApply("org.setEntityRule", { kind: "company", value: p.createRuleCompanyId, folderId: existing.id });
      }
      queueMicrotask(() => {
        window.__resonantPush?.("feed.changed", null);
        window.__resonantPush?.("meeting.changed", null);
      });
      return mockMeetings();
    }
    case "meetings.notes":
    case "meetings.bookmark":
    case "meetings.audioSettings":
      return { ok: true };
    case "mcp.status":
      return mockMcp;
    case "mcp.refresh":
      await new Promise((r) => setTimeout(r, 500));
      if (mockMcp.enabled) mockMcp = { ...mockMcp, registeredClients: [...new Set([...mockMcp.registeredClients, ...(mockMcp.installedClients ?? [])])] };
      return mockMcp;
    case "mcp.register": {
      const { id } = params as { id: string };
      const name = mockMcp.clients?.find((c) => c.id === id)?.name;
      if (name) mockMcp = { ...mockMcp, registeredClients: [...new Set([...mockMcp.registeredClients, name])] };
      return mock("mcp.check", undefined);
    }
    case "mcp.check": {
      await new Promise((r) => setTimeout(r, 900));
      if (mockMcp.enabled) mockMcp = { ...mockMcp, registeredClients: [...new Set([...mockMcp.registeredClients, ...(mockMcp.installedClients ?? [])])] };
      const ok = mockMcp.enabled;
      const detail = ok ? "Server answered with 14 tools." : "The wrapper isn't installed. Turn MCP on.";
      const result: MCPCheck = {
        serverOK: ok, toolCount: ok ? 14 : 0, serverDetail: detail, checkedAt: new Date().toISOString(),
        clients: (mockMcp.clients ?? []).map(({ name, installed, auto, manualHint }) => {
          const registered = mockMcp.registeredClients.includes(name);
          if (installed && !auto) return { name, state: "manual" as const, detail: manualHint ?? "" };
          const state = !installed && !registered ? "notInstalled" : !registered ? "notRegistered" : ok ? "ok" : "serverFailed";
          return { name, state, detail: state === "notInstalled" ? "Not installed on this Mac." : state === "notRegistered" ? "Installed, but Resonant isn't in its config. Refresh to add it." : detail };
        }),
      };
      mockMcp = { ...mockMcp, lastCheck: result, health: ok ? "ok" : "off" };
      queueMicrotask(() => window.__resonantPush?.("mcp.changed", mockMcp));
      return result;
    }
    case "mcp.setEnabled": {
      const p = params as { enabled: boolean };
      mockMcp = { ...mockMcp, enabled: p.enabled, active: p.enabled };
      queueMicrotask(() => window.__resonantPush?.("mcp.changed", mockMcp));
      return mockMcp;
    }
    case "mcp.openClient": {
      const p = params as { id: string; prompt?: string };
      const client = mockMcp.clients?.find((c) => c.id === p.id);
      const clientName = client?.name ?? p.id;
      return {
        opened: true,
        clientId: p.id,
        clientName,
        method: MOCK_DEEP_LINK_IDS.has(p.id) ? "deeplink" : "app",
        copiedToClipboard: !MOCK_DEEP_LINK_IDS.has(p.id),
        message: MOCK_DEEP_LINK_IDS.has(p.id)
          ? `Opened ${clientName}.`
          : `Opened ${clientName}. Prompt copied to clipboard.`,
      } satisfies ClientLaunchResult;
    }
    case "memo.record": {
      const startedAt = new Date().toISOString();
      MOCK_SNAPSHOT.isRecording = true;
      MOCK_SNAPSHOT.recordingStartedAt = startedAt;
      MOCK_SNAPSHOT.activeAudioSource = "memo";
      MOCK_SNAPSHOT.activeMicName = "MacBook Pro Microphone";
      queueMicrotask(() => window.__resonantPush?.("recording.changed", {
        isRecording: true,
        startedAt,
        source: "memo",
        micName: "MacBook Pro Microphone",
      }));
      return { isRecording: true, startedAt, source: "memo" as AudioSource, micName: "MacBook Pro Microphone" };
    }
    case "memo.stop": {
      MOCK_SNAPSHOT.isRecording = false;
      MOCK_SNAPSHOT.recordingStartedAt = null;
      MOCK_SNAPSHOT.activeAudioSource = null;
      MOCK_SNAPSHOT.activeMicName = null;
      queueMicrotask(() => window.__resonantPush?.("recording.changed", {
        isRecording: false,
        startedAt: null,
        source: null,
        micName: null,
      }));
      return { isRecording: false, startedAt: null, source: null, micName: null };
    }
    case "commands.targets": {
      const webhookTargets: CommandTarget[] = hydrateMockWebhooks().map((w) => ({
        id: w.id,
        name: w.name,
        installed: w.enabled,
        supportsDeepLink: true,
        kind: "webhook",
        preset: w.preset,
        host: w.host ?? null,
        hasSecret: w.hasSecret,
        enabled: w.enabled,
        triggerPrefix: w.triggerPrefix ?? null,
      }));
      const localTargets: CommandTarget[] = [
        "claude-code", "claude-desktop", "openclaw", "grokbot", "cursor", "codex", "chatgpt", "zed", "perplexity", "raycast", "warp", "vscode", "rex",
      ].map((id) => {
        const client = MOCK_MCP_CLIENTS.find((c) => c.id === id);
        return {
          id,
          name: client?.name ?? id,
          installed: client?.installed ?? false,
          supportsDeepLink: MOCK_DEEP_LINK_IDS.has(id),
          kind: "local",
        } satisfies CommandTarget;
      });
      return [...webhookTargets, ...localTargets];
    }
    case "commands.webhooks.list":
      return hydrateMockWebhooks();
    case "commands.webhooks.save": {
      const p = params as SaveCommandWebhookParams;
      const name = p.name?.trim();
      if (!name) throw new Error("Enter a connection name.");
      const checked = validateWebhookUrl(p.url ?? "");
      if (!checked.ok) throw new Error(checked.error ?? "Invalid webhook URL.");
      const rawId = p.id?.trim();
      let id: string;
      let existing: CommandWebhookDTO | undefined;
      if (rawId) {
        if (!rawId.startsWith("webhook-") || rawId === "webhook-") {
          throw new Error("Invalid webhook identifier.");
        }
        existing = mockCommandWebhooks.find((w) => w.id === rawId);
        if (!existing) {
          throw new Error("Webhook destination not found.");
        }
        id = rawId;
      } else {
        id = `webhook-${crypto.randomUUID()}`;
      }

      const authMode = p.authMode ?? "bearer";
      const originChanged = Boolean(
        existing && webhookEndpointOrigin(p.url ?? "") !== webhookEndpointOrigin(existing.url),
      );
      if (originChanged) {
        if (authMode !== "none" && (p.clearSecret || !p.secret?.trim())) {
          throw new Error("Endpoint changed. Enter a new webhook key before saving.");
        }
        if (authMode === "none") {
          mockWebhookSecrets.delete(id);
        }
      }

      if (p.clearSecret) {
        mockWebhookSecrets.delete(id);
      } else if (p.secret !== undefined && p.secret.trim()) {
        mockWebhookSecrets.set(id, p.secret.trim());
      } else if (p.pairingSessionId?.trim() && mockPendingPairing?.payload.sessionId === p.pairingSessionId.trim()) {
        const pendingOrigin = webhookEndpointOrigin(mockPendingPairing.payload.url);
        const saveOrigin = webhookEndpointOrigin(p.url ?? "");
        if (pendingOrigin && saveOrigin && pendingOrigin === saveOrigin && mockPendingPairing.secret?.trim()) {
          mockWebhookSecrets.set(id, mockPendingPairing.secret.trim());
        }
      }
      if (p.pairingSessionId?.trim() && mockPairingSession?.sessionId === p.pairingSessionId.trim()) {
        mockPairingSession = null;
        mockPendingPairing = null;
      }

      const prevHeaders = !originChanged && existing ? (mockWebhookHeaders.get(id) ?? {}) : {};
      const nextHeaders: Record<string, string> = {};
      for (const keepKey of p.keepExtraHeaderNames ?? []) {
        const trimmedKey = keepKey.trim();
        if (trimmedKey && prevHeaders[trimmedKey]) {
          nextHeaders[trimmedKey] = prevHeaders[trimmedKey];
        }
      }
      for (const [rawKey, rawVal] of Object.entries(p.extraHeaders ?? {})) {
        const k = rawKey.trim();
        const v = rawVal.trim();
        if (k && v) nextHeaders[k] = v;
      }
      if (Object.keys(nextHeaders).length > 0) {
        mockWebhookHeaders.set(id, nextHeaders);
      } else {
        mockWebhookHeaders.delete(id);
      }

      const nextItem: CommandWebhookDTO = {
        id,
        name,
        preset: p.preset ?? "custom",
        url: p.url.trim(),
        host: checked.host ?? null,
        authMode,
        authHeaderName: p.authHeaderName?.trim() || null,
        signaturePrefix: p.signaturePrefix ?? null,
        payloadFormat: p.payloadFormat ?? "text",
        triggerPrefix: p.triggerPrefix?.trim() || null,
        includeContext: Boolean(p.includeContext),
        extraHeaderNames: Object.keys(nextHeaders).sort(),
        enabled: p.enabled !== false,
        hasSecret: Boolean(mockWebhookSecrets.get(id)?.trim()),
        secretHint: maskMockSecret(mockWebhookSecrets.get(id)),
      };
      const idx = mockCommandWebhooks.findIndex((w) => w.id === id);
      if (idx >= 0) mockCommandWebhooks[idx] = nextItem;
      else mockCommandWebhooks.push(nextItem);
      if (p.setAsDefault) mockFullSettings.aiCommandDefaultBotId = id;
      return hydrateMockWebhooks();
    }
    case "commands.webhooks.delete": {
      const p = params as { id: string };
      mockCommandWebhooks = mockCommandWebhooks.filter((w) => w.id !== p.id);
      mockWebhookSecrets.delete(p.id);
      mockWebhookHeaders.delete(p.id);
      if (mockFullSettings.aiCommandDefaultBotId === p.id) {
        mockFullSettings.aiCommandDefaultBotId = "claude-code";
      }
      if (mockFullSettings.aiCommandFolderBindings) {
        mockFullSettings.aiCommandFolderBindings = mockFullSettings.aiCommandFolderBindings.filter((b) => b.botId !== p.id);
      }
      return hydrateMockWebhooks();
    }
    case "commands.webhooks.test": {
      const p = (params ?? {}) as { id?: string; draft?: SaveCommandWebhookParams; prompt?: string };
      if (p.draft) {
        const checked = validateWebhookUrl(p.draft.url ?? "");
        if (!checked.ok) {
          return { ok: false, statusCode: null, latencyMs: 12, message: checked.error ?? "Invalid webhook URL.", responsePreview: null } satisfies CommandWebhookTestResult;
        }
        const draftId = p.draft.id?.trim();
        const existing = draftId && draftId.startsWith("webhook-")
          ? mockCommandWebhooks.find((w) => w.id === draftId)
          : undefined;
        const originChanged = Boolean(
          existing && webhookEndpointOrigin(p.draft.url ?? "") !== webhookEndpointOrigin(existing.url),
        );
        const authMode = p.draft.authMode ?? "bearer";
        if (originChanged && authMode !== "none" && (p.draft.clearSecret || !p.draft.secret?.trim())) {
          return { ok: false, statusCode: null, latencyMs: 12, message: "Endpoint changed. Enter a new webhook key before testing.", responsePreview: null } satisfies CommandWebhookTestResult;
        }
        const hasSecret = p.draft.clearSecret
          ? false
          : Boolean(p.draft.secret?.trim())
            || Boolean(
              p.draft.pairingSessionId?.trim()
              && mockPendingPairing?.payload.sessionId === p.draft.pairingSessionId.trim()
              && webhookEndpointOrigin(mockPendingPairing.payload.url) === webhookEndpointOrigin(p.draft.url ?? "")
              && mockPendingPairing.secret?.trim(),
            )
            || (!originChanged && Boolean(existing && mockWebhookSecrets.get(existing.id)?.trim()));
        if (authMode !== "none" && !hasSecret) {
          return { ok: false, statusCode: null, latencyMs: 14, message: "Missing webhook key or signing secret.", responsePreview: null } satisfies CommandWebhookTestResult;
        }
        const hasHeaders =
          Object.keys(p.draft.extraHeaders ?? {}).length > 0 ||
          (!originChanged && (p.draft.keepExtraHeaderNames?.length ?? 0) > 0);
        const isAuthenticated = authMode !== "none" || hasHeaders;
        return {
          ok: true,
          statusCode: 200,
          latencyMs: 84,
          message: `HTTP 200 · ${checked.host}`,
          responsePreview: isAuthenticated ? null : '{"ok":true}',
        } satisfies CommandWebhookTestResult;
      }

      const targetId = p.id?.trim();
      const existing = targetId ? mockCommandWebhooks.find((w) => w.id === targetId) : undefined;
      if (!existing) {
        return { ok: false, statusCode: null, latencyMs: 12, message: "Webhook destination not found.", responsePreview: null } satisfies CommandWebhookTestResult;
      }
      const checked = validateWebhookUrl(existing.url);
      if (!checked.ok) {
        return { ok: false, statusCode: null, latencyMs: 12, message: checked.error ?? "Invalid webhook URL.", responsePreview: null } satisfies CommandWebhookTestResult;
      }
      const hasSecret = Boolean(mockWebhookSecrets.get(existing.id)?.trim());
      if (existing.authMode !== "none" && !hasSecret) {
        return { ok: false, statusCode: null, latencyMs: 14, message: "Missing webhook key or signing secret.", responsePreview: null } satisfies CommandWebhookTestResult;
      }
      const hasHeaders = Object.keys(mockWebhookHeaders.get(existing.id) ?? {}).length > 0;
      const isAuthenticated = existing.authMode !== "none" || hasHeaders;
      return {
        ok: true,
        statusCode: 200,
        latencyMs: 84,
        message: `HTTP 200 · ${checked.host}`,
        responsePreview: isAuthenticated ? null : '{"ok":true}',
      } satisfies CommandWebhookTestResult;
    }
    case "commands.pairing.start": {
      const p = (params ?? {}) as { preset?: CommandWebhookPreset; launchApp?: boolean };
      const preset: CommandWebhookPreset = p.preset ?? "grokbot";
      const sessionId = `pair-${crypto.randomUUID()}`;
      const nonce = crypto.randomUUID().replace(/-/g, "");
      const callbackUrl = `http://127.0.0.1:49222/pairing/${nonce}`;
      const deepLinkUrl = `resonant://commands/connect?state=${nonce}&preset=${preset}`;
      mockPairingSession = { sessionId, nonce, preset, callbackUrl, deepLinkUrl };
      mockPendingPairing = null;
      const instructions = buildAgentSetupInstructions({
        preset,
        callbackUrl,
        deepLinkUrl,
        compact: preset === "grokbot" && Boolean(p.launchApp),
      });
      const canLaunch = preset === "grokbot" || preset === "openclaw";
      const launchedApp = Boolean(p.launchApp && canLaunch);
      return {
        sessionId,
        nonce,
        preset,
        callbackUrl,
        deepLinkUrl,
        instructions,
        expiresAt: new Date(Date.now() + 10 * 60_000).toISOString(),
        launchedApp,
        launchMethod: launchedApp ? "deeplink" : null,
        copiedToClipboard: true,
        launchMessage: launchedApp
          ? `Opened ${preset === "grokbot" ? "GrokBot" : "OpenClaw"} — setup instructions copied too.`
          : "Setup instructions copied to clipboard.",
      } satisfies CommandPairingStartResult;
    }
    case "commands.pairing.pending":
      return { pending: mockPendingPairing?.payload ?? null, error: null };
    case "commands.pairing.cancel": {
      const p = (params ?? {}) as { sessionId?: string };
      if (!p.sessionId || mockPairingSession?.sessionId === p.sessionId) {
        mockPairingSession = null;
        mockPendingPairing = null;
      }
      return { ok: true };
    }
    case "commands.pickFolder":
      return { path: "/Users/example/Code/parakeet-swift" };
    case "commands.run": {
      const p = params as { prompt: string; botId?: string; folderPath?: string };
      const folder = (p.folderPath ?? mockFullSettings.aiCommandDefaultFolder ?? "").trim() || null;
      const resolved = resolveCommandTarget({
        folder,
        bindings: mockFullSettings.aiCommandFolderBindings,
        defaultBotId: mockFullSettings.aiCommandDefaultBotId,
        explicitBotId: p.botId,
        prompt: p.prompt,
        webhooks: mockCommandWebhooks,
      });
      const botId = resolved.botId;
      const webhook = botId.startsWith("webhook-")
        ? mockCommandWebhooks.find((w) => w.id === botId)
        : undefined;
      const clientName = webhook?.name ?? MOCK_MCP_CLIENTS.find((c) => c.id === botId)?.name ?? botId;
      const text = (resolved.strippedPrompt ?? p.prompt).trim();
      const entryId = `cmd-${Date.now()}`;
      const mockReply = webhook ? `${clientName} finished: “${text}”` : null;
      const mockSteps = webhook ? [`Sending to ${clientName}…`, "Parsing response…"] : null;
      MOCK_SNAPSHOT.items.unshift({
        id: entryId,
        kind: "command",
        title: "",
        text,
        date: new Date().toISOString(),
        appName: clientName,
        bundleId: botId,
        url: null,
        folderPath: folder,
        durationSeconds: 0,
        wordCount: text ? text.split(/\s+/).length : 0,
        ...(mockReply ? { replyText: mockReply } : {}),
        ...(mockSteps ? { commandSteps: mockSteps } : {}),
      });
      MOCK_SNAPSHOT.counts.command = (MOCK_SNAPSHOT.counts.command ?? 0) + 1;
      queueMicrotask(() => window.__resonantPush?.("feed.changed", null));
      if (webhook) {
        return {
          opened: true,
          clientId: botId,
          clientName,
          method: "webhook",
          copiedToClipboard: false,
          message: `Sent to ${clientName}.`,
          replyText: mockReply,
          steps: mockSteps,
          itemId: entryId,
        } satisfies ClientLaunchResult;
      }
      return {
        opened: true,
        clientId: botId,
        clientName,
        method: MOCK_DEEP_LINK_IDS.has(botId) ? "deeplink" : "clipboard",
        copiedToClipboard: !MOCK_DEEP_LINK_IDS.has(botId),
        message: `Dispatched to ${clientName}.`,
        itemId: entryId,
      } satisfies ClientLaunchResult;
    }
    case "appleNotes.status":
      return mockAppleNotes;
    case "appleNotes.configure": {
      const p = (params ?? {}) as { enabled?: boolean; folderName?: string; accountName?: string; includeTranscript?: boolean };
      const wasEnabled = mockAppleNotes.enabled;
      mockAppleNotes = {
        ...mockAppleNotes,
        enabled: p.enabled ?? mockAppleNotes.enabled,
        folderName: p.folderName?.trim() || mockAppleNotes.folderName,
        accountName: p.accountName ?? mockAppleNotes.accountName,
        includeTranscript: p.includeTranscript ?? mockAppleNotes.includeTranscript,
      };
      if (mockAppleNotes.enabled && !wasEnabled) {
        mockAppleNotes = {
          ...mockAppleNotes,
          syncedCount: mockAppleNotes.totalCount,
          lastSyncedAt: new Date().toISOString(),
          lastSummary: `Synced ${mockAppleNotes.totalCount} meetings`,
          lastError: null,
        };
      }
      queueMicrotask(() => window.__resonantPush?.("appleNotes.changed", mockAppleNotes));
      return mockAppleNotes;
    }
    case "appleNotes.syncAll": {
      mockAppleNotes = { ...mockAppleNotes, isSyncing: true, progressCompleted: 0, progressTotal: mockAppleNotes.totalCount, lastError: null };
      window.__resonantPush?.("appleNotes.changed", mockAppleNotes);
      await new Promise((r) => setTimeout(r, 250));
      mockAppleNotes = {
        ...mockAppleNotes,
        isSyncing: false,
        progressCompleted: mockAppleNotes.totalCount,
        syncedCount: mockAppleNotes.totalCount,
        lastSyncedAt: new Date().toISOString(),
        lastSummary: `All ${mockAppleNotes.totalCount} meetings up to date`,
      };
      queueMicrotask(() => window.__resonantPush?.("appleNotes.changed", mockAppleNotes));
      return mockAppleNotes;
    }
    case "appleNotes.syncMeeting": {
      const p = params as { id: string };
      const already = mockAppleNotesSyncedIds.has(p.id);
      mockAppleNotesSyncedIds.add(p.id);
      return { ok: true, synced: true, skipped: already, action: already ? null : "created", error: null } satisfies AppleNotesMeetingSyncResult;
    }
    case "appleNotes.openNote":
    case "appleNotes.openFolder":
    case "appleNotes.openPrivacy":
      return { ok: true };
    case "localSync.status":
      return mockLocalSync;
    case "localSync.setEnabled": {
      const p = params as { enabled: boolean };
      mockLocalSync = {
        ...mockLocalSync,
        enabled: Boolean(p?.enabled),
        isRunning: Boolean(p?.enabled),
        activePairing: p?.enabled ? mockLocalSync.activePairing : null,
      };
      queueMicrotask(() => window.__resonantPush?.("localSync.changed", mockLocalSync));
      return mockLocalSync;
    }
    case "localSync.startPairing": {
      const expiresAt = new Date(Date.now() + 5 * 60 * 1000).toISOString();
      mockLocalSync = {
        ...mockLocalSync,
        enabled: true,
        isRunning: true,
        activePairing: {
          payloadUri: `resonant-sync://pair?v=1&id=mac-dev-01&name=Resonant+Mac&pk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA%3D&tok=demo-token&exp=${Math.floor(Date.now() / 1000) + 300}&svc=Resonant+Mac&host=127.0.0.1&port=51234`,
          qrDataUrl: null,
          expiresAt,
          serviceName: "Resonant Mac (mac-dev-)",
          directHost: "127.0.0.1",
          directPort: 51234,
        },
      };
      queueMicrotask(() => window.__resonantPush?.("localSync.changed", mockLocalSync));
      return mockLocalSync;
    }
    case "localSync.cancelPairing": {
      mockLocalSync = { ...mockLocalSync, activePairing: null };
      queueMicrotask(() => window.__resonantPush?.("localSync.changed", mockLocalSync));
      return mockLocalSync;
    }
    case "localSync.unpairDevice": {
      const p = params as { deviceId: string };
      mockLocalSync = {
        ...mockLocalSync,
        pairedDevices: mockLocalSync.pairedDevices.filter((d) => d.deviceId !== p?.deviceId),
      };
      queueMicrotask(() => window.__resonantPush?.("localSync.changed", mockLocalSync));
      return mockLocalSync;
    }
    case "settings.full":
      return mockFullSettings;
    case "settings.update": {
      const p = params as { patch: Partial<FullSettings> & Record<string, unknown> };
      const prevLabs = {
        allIndicators: Boolean(mockFullSettings.labsAllIndicatorsEnabled),
        clearGlassPill: Boolean(mockFullSettings.glassPillClearGlass),
        glassCircle: Boolean(mockFullSettings.glassCircleEnabled),
        liveFieldStreaming: Boolean(mockFullSettings.liveFieldStreamingEnabled),
        meetingTags: Boolean(mockFullSettings.labsMeetingTagsEnabled),
        smartAutoStop: Boolean(mockFullSettings.labsSmartAutoStopEnabled),
      };
      const next = { ...mockFullSettings, ...p.patch } as FullSettings & Record<string, unknown>;
      if (typeof p.patch.labsAllIndicatorsEnabled === "boolean") {
        next.labsAllIndicatorsEnabled = p.patch.labsAllIndicatorsEnabled;
        next.glassOnlyIndicators = !p.patch.labsAllIndicatorsEnabled;
        if (!p.patch.labsAllIndicatorsEnabled) {
          next.dictationIndicatorStyle = "bottomPill";
          next.dictationAtBottom = true;
          next.bottomPillLayout = "glass";
          next.meetingIndicatorStyle = "screenEdge";
        }
      } else if (typeof p.patch.glassOnlyIndicators === "boolean") {
        next.glassOnlyIndicators = p.patch.glassOnlyIndicators;
        next.labsAllIndicatorsEnabled = !p.patch.glassOnlyIndicators;
      }
      if (typeof p.patch.dictationIndicatorStyle === "string") {
        next.dictationAtBottom = p.patch.dictationIndicatorStyle === "bottomPill";
      } else if (typeof p.patch.dictationAtBottom === "boolean") {
        next.dictationIndicatorStyle = p.patch.dictationAtBottom ? "bottomPill" : "notch";
      }
      if (next.hipaaMode || next.analyticsEnabled === false) {
        next.extendedTelemetryEnabled = false;
      } else if (typeof p.patch.extendedTelemetryEnabled === "boolean") {
        next.extendedTelemetryEnabled = p.patch.extendedTelemetryEnabled;
      } else if (!next.extendedTelemetryEnabled) {
        const turnedOnLabs =
          (!prevLabs.allIndicators && Boolean(next.labsAllIndicatorsEnabled))
          || (!prevLabs.clearGlassPill && Boolean(next.glassPillClearGlass))
          || (!prevLabs.glassCircle && Boolean(next.glassCircleEnabled))
          || (!prevLabs.liveFieldStreaming && Boolean(next.liveFieldStreamingEnabled))
          || (!prevLabs.meetingTags && Boolean(next.labsMeetingTagsEnabled))
          || (!prevLabs.smartAutoStop && Boolean(next.labsSmartAutoStopEnabled));
        if (turnedOnLabs) next.extendedTelemetryEnabled = true;
      }
      if (p.patch.resetGlassCirclePosition === true) {
        next.isGlassCircleAtHome = true;
      }
      // Same clamps as WebUIBridge.applyIndicatorCustomizationPatch.
      const clamp = (v: number, lo: number, hi: number) => Math.min(hi, Math.max(lo, v));
      if (typeof p.patch.glassOrbOpacity === "number") next.glassOrbOpacity = clamp(p.patch.glassOrbOpacity, 0.35, 1);
      if (typeof p.patch.glassOrbPositionX === "number") next.glassOrbPositionX = clamp(p.patch.glassOrbPositionX, 0, 1);
      if (typeof p.patch.glassOrbPositionY === "number") next.glassOrbPositionY = clamp(p.patch.glassOrbPositionY, 0, 1);
      if ("pinnedDisplayId" in p.patch) {
        const rawPinned = p.patch.pinnedDisplayId;
        if (rawPinned === null) {
          next.pinnedDisplayId = null;
        } else if (typeof rawPinned === "number" && Number.isSafeInteger(rawPinned) && rawPinned > 0) {
          next.pinnedDisplayId = rawPinned;
        } else {
          next.pinnedDisplayId = mockFullSettings.pinnedDisplayId;
        }
      }
      if (typeof p.patch.microphoneSelection === "string") {
        if (p.patch.microphoneSelection === "automatic") {
          next.inputDeviceUID = null;
          next.followSystemMicrophone = false;
        } else if (p.patch.microphoneSelection === "systemDefault") {
          next.inputDeviceUID = null;
          next.followSystemMicrophone = true;
        } else {
          next.inputDeviceUID = p.patch.microphoneSelection;
        }
      }
      if (typeof p.patch.hotkeyTrigger === "string") {
        next.hotkeyTriggerLabel = next.hotkeyTriggerOptions?.find((o) => o.id === p.patch.hotkeyTrigger)?.label ?? p.patch.hotkeyTrigger;
      }
      if (p.patch.hotkeyTrigger !== undefined || p.patch.aiCommandsEnabled !== undefined || p.patch.hotkeyMode !== undefined) {
        const keycap = next.hotkeyTrigger === "rightOption" ? "⌥R" : next.hotkeyTrigger.startsWith("custom:") ? next.hotkeyTriggerLabel : "fn";
        const baseLegend = [
          { id: "dictate", action: "Dictate", prefix: next.hotkeyMode === "toggle" ? "Tap" : "Hold", keys: [keycap] },
          { id: "lock-space", action: "Hands-free", prefix: null, keys: [keycap, "Space"] },
          { id: "memo", action: "Memo", prefix: null, keys: [keycap, "⌃ Control"] },
        ];
        if (next.aiCommandsEnabled !== false) {
          baseLegend.push({ id: "command", action: "Command", prefix: null, keys: [keycap, "⇧ Shift"] });
        }
        next.hotkeyShortcutsLegend = baseLegend;
      }
      if (p.patch.transcriptionLanguage !== undefined) {
        const trimmed = String(p.patch.transcriptionLanguage).trim().toLowerCase();
        next.transcriptionLanguage = trimmed || "auto";
      }
      if (Array.isArray(p.patch.primedLanguages)) {
        const seen = new Set<string>();
        const normalized: string[] = [];
        for (const raw of p.patch.primedLanguages) {
          const code = String(raw).trim().toLowerCase();
          if (!code || code === "auto" || seen.has(code)) continue;
          seen.add(code);
          normalized.push(code);
          if (normalized.length === 2) break;
        }
        next.primedLanguages = normalized;
      }
      if (Array.isArray(p.patch.selfEmails)) {
        mockOrg.selfEmails = p.patch.selfEmails.map((s) => String(s).trim().toLowerCase()).filter(Boolean);
        next.selfEmails = [...mockOrg.selfEmails];
      }
      if (Array.isArray(p.patch.sidebarHiddenShortcuts)) {
        mockOrg.sidebarHiddenShortcuts = p.patch.sidebarHiddenShortcuts.map(String).filter((k) => k !== "home");
        next.sidebarHiddenShortcuts = [...mockOrg.sidebarHiddenShortcuts];
        queueMicrotask(() => window.__resonantPush?.("feed.changed", null));
      }
      if (Array.isArray(p.patch.writingStyleRules)) {
        next.writingStyleRules = normalizeMockWritingStyleRules(p.patch.writingStyleRules);
      }
      if (p.patch.aiCommandReplyMode !== undefined) {
        if (p.patch.aiCommandReplyMode === "adaptive" || p.patch.aiCommandReplyMode === "pill" || p.patch.aiCommandReplyMode === "openApp") {
          next.aiCommandReplyMode = p.patch.aiCommandReplyMode;
        } else {
          next.aiCommandReplyMode = mockFullSettings.aiCommandReplyMode;
        }
      }
      const { showInDock, launchAtLogin, betaUpdates, dictationAtBottom, hipaaMode = false } = next;
      if (hipaaMode) {
        next.cloudPersonalizationExamplesEnabled = false;
      }
      if (hipaaMode !== mockPersonalization.hipaaMode) {
        mockPersonalization = { ...mockPersonalization, hipaaMode, cloudExamplesEnabled: false, effectiveCloudExamplesEnabled: false };
        queueMicrotask(() => window.__resonantPush?.("mcp.remoteChanged", buildMockRemoteMcpStatus(hipaaMode)));
      } else if (typeof p.patch.cloudPersonalizationExamplesEnabled === "boolean") {
        const enabled = p.patch.cloudPersonalizationExamplesEnabled && !hipaaMode;
        next.cloudPersonalizationExamplesEnabled = enabled;
        mockPersonalization = {
          ...mockPersonalization,
          cloudExamplesEnabled: enabled,
          effectiveCloudExamplesEnabled: enabled,
        };
      }
      mockFullSettings = next;
      mockSettings = { showInDock, launchAtLogin, betaUpdates, dictationAtBottom };
      return mockFullSettings;
    }
    case "dictionary.list":
      return mockDictionary;
    case "dictionary.add": {
      const p = params as { spoken?: string; written: string };
      const written = p.written.trim();
      if (!written) throw new Error("Enter a word or phrase.");
      const spoken = p.spoken?.trim() || written.toLowerCase();
      if (spoken === written) {
        throw new Error("Enter a different “When I say” form when the written form is already lowercase.");
      }
      mockDictionary = [
        { id: "d-" + Math.random().toString(36).slice(2, 8), spoken, written, autoLearned: false },
        ...mockDictionary,
      ];
      return mockDictionary;
    }
    case "dictionary.delete": {
      const p = params as { id: string };
      mockDictionary = mockDictionary.filter((d) => d.id !== p.id);
      return mockDictionary;
    }
    case "vault.info":
      return {
        workspacePath: "/Users/example/Documents/Resonant",
        dictationCount: MOCK_SNAPSHOT.counts.dictation,
        meetingCount: MOCK_SNAPSHOT.counts.meeting,
        memoCount: MOCK_SNAPSHOT.counts.memo,
        historyRetentionDays: 365,
        mcpEnabled: mockMcp.enabled,
        mcpActive: mockMcp.active,
      } satisfies VaultInfo;
    case "vault.reveal":
    case "vault.revealArchive":
    case "app.openCommunity":
      return { ok: true };
    case "workspace.clear":
      return { ok: true };
    case "app.updateState":
      return { available: false, version: null, displayVersion: null, phase: null, title: null, subtitle: null, canRelaunch: false };
    case "app.checkForUpdates":
    case "app.relaunchForUpdate":
    case "onboarding.reopen":
    case "account.signIn":
      return { ok: true };
    case "account.signOut":
      mockFullSettings = { ...mockFullSettings, isLoggedIn: false, userEmail: null, userDisplayName: null };
      return mockFullSettings;
    case "mic.refresh":
      return mockFullSettings;
    case "mic.reorder": {
      const { uids } = params as { uids: string[] };
      mockFullSettings = { ...mockFullSettings, microphonePriorityUIDs: uids };
      return mockFullSettings;
    }
    case "mic.forget": {
      const { uid } = params as { uid: string };
      mockFullSettings = {
        ...mockFullSettings,
        microphonePriorityUIDs: (mockFullSettings.microphonePriorityUIDs ?? []).filter((x) => x !== uid),
      };
      return mockFullSettings;
    }
    case "mic.testStart":
    case "mic.testStop":
      return { ok: true };
    case "diagnostics.pasteTest":
      return {
        deliveryMode: mockFullSettings.pasteDeliveryMode ?? "auto",
        targetApplicationName: "Resonant",
        targetBundleId: "com.resonance.resonant",
        accessibilityTrusted: true,
        secureInputActive: false,
        blockingModifierFlags: 0,
        deliverySucceeded: true,
        failureType: null,
      };
    case "voice.status":
      return mockVoiceStatusSnapshot();
    case "voice.mergeSuggestions":
      return buildMockVoiceMergeOverview();
    case "voice.enrollStart":
      mockVoiceStatus = { ...mockVoiceStatus, isRecording: true, elapsed: 4.5, progress: 0.375, canStopAndSave: true, level: 0.52 };
      return mockVoiceStatusSnapshot();
    case "voice.enrollSave":
      mockVoiceStatus = { ...mockVoiceStatus, isRecording: false, hasVoiceProfile: true, elapsed: 0, progress: 1, canStopAndSave: false };
      return mockVoiceStatusSnapshot();
    case "voice.enrollCancel":
      mockVoiceStatus = { ...mockVoiceStatus, isRecording: false, elapsed: 0, progress: 0, canStopAndSave: false };
      return mockVoiceStatusSnapshot();
    case "voice.deleteProfile":
      mockVoiceStatus = { ...mockVoiceStatus, hasVoiceProfile: false };
      return mockVoiceStatusSnapshot();
    case "voice.resetVoiceprints":
      mockVoiceprints = [];
      mockVoiceStatus = { ...mockVoiceStatus, voiceprintCount: 0, mergeSuggestionCount: 0, isVaultCorrupt: false };
      return mockVoiceStatusSnapshot();
    case "smartLinks.list":
      return mockSmartLinks;
    case "smartLinks.add": {
      const p = params as { trigger: string; url: string; label?: string; isEnabled?: boolean };
      mockSmartLinks = [...mockSmartLinks, { id: `sl-${Date.now()}`, trigger: p.trigger, url: p.url, label: p.label || p.trigger, isEnabled: p.isEnabled ?? true }];
      return mockSmartLinks;
    }
    case "smartLinks.update": {
      const p = params as Partial<SmartLinkDTO> & { id: string };
      mockSmartLinks = mockSmartLinks.map((x) => (x.id === p.id ? { ...x, ...p } : x));
      return mockSmartLinks;
    }
    case "smartLinks.delete": {
      const { id } = params as { id: string };
      mockSmartLinks = mockSmartLinks.filter((x) => x.id !== id);
      return mockSmartLinks;
    }
    case "personalization.status":
      return mockPersonalization;
    case "personalization.setCloudExamples": {
      const enabled = (params as { enabled: boolean }).enabled && !mockPersonalization.hipaaMode;
      mockPersonalization = { ...mockPersonalization, cloudExamplesEnabled: enabled, effectiveCloudExamplesEnabled: enabled };
      return mockPersonalization;
    }
    case "personalization.toggleEntity": {
      const p = params as { id: string; action: "pin" | "suppress"; isSuppressed?: boolean };
      mockPersonalization = {
        ...mockPersonalization,
        entities: mockPersonalization.entities.map((e) => {
          if (e.id !== p.id) return e;
          if (p.action === "pin") {
            return { ...e, isUserPinned: !e.isUserPinned };
          }
          const nextSuppressed = p.isSuppressed ?? !e.isSuppressed;
          return {
            ...e,
            isSuppressed: nextSuppressed,
            eligibility: nextSuppressed ? "suppressed" : "recognition_eligible",
          };
        }),
      };
      return mockPersonalization;
    }
    case "personalization.togglePreference": {
      const p = params as { id: string; isSuppressed: boolean };
      mockPersonalization = {
        ...mockPersonalization,
        formatPreferences: mockPersonalization.formatPreferences.map((fp) =>
          fp.id === p.id
            ? { ...fp, isSuppressed: p.isSuppressed, eligibility: p.isSuppressed ? "suppressed" : "formatter_eligible" }
            : fp
        ),
      };
      return mockPersonalization;
    }
    case "personalization.reset":
      mockPersonalization = { ...mockPersonalization, entities: [], formatPreferences: [], styles: [], eligibleTermsCount: 0, eligibleHabitsCount: 0, eligibleFormattingCount: 0, correctionEventsCount: 0 };
      return mockPersonalization;
    case "meetings.update":
    case "meetings.toggleActionItem":
    case "meetings.renameSpeaker":
      return mockMeetingDetail((params as { id: string }).id);
    case "meetings.regenerateNotes": {
      const id = (params as { id: string }).id;
      mockEnhancedEngineByMeeting[id] = mockResolve("meetings").label;
      queueMicrotask(() => window.__resonantPush?.("meeting.changed", null));
      return mockMeetingDetail(id);
    }
    case "meetings.importAudio":
      return { ok: true };
    case "templates.list":
      return mockTemplates;
    case "templates.save": {
      const p = params as { id?: string; name: string; summary?: string; iconName?: string; sections: MeetingTemplateDTO["sections"] };
      if (p.id) {
        mockTemplates = mockTemplates.map((t) => (t.id === p.id ? { ...t, name: p.name, summary: p.summary ?? t.summary, sections: p.sections } : t));
      } else {
        mockTemplates = [...mockTemplates, { id: `custom_${Date.now()}`, name: p.name, summary: p.summary ?? "", iconName: p.iconName ?? "doc.text", isBuiltIn: false, sections: p.sections }];
      }
      return mockTemplates;
    }
    case "templates.delete": {
      const { id } = params as { id: string };
      mockTemplates = mockTemplates.filter((t) => t.id !== id || t.isBuiltIn);
      return mockTemplates;
    }
    case "webhooks.deliveries":
    case "webhooks.retry":
      return [] satisfies WebhookDeliveryDTO[];
    case "insights.snapshot": {
      const p = (params ?? {}) as { range?: string };
      return {
        range: p.range ?? "All",
        totalDictations: 214,
        totalDictationWords: 12450,
        totalDictationSeconds: 3100,
        totalMemos: 12,
        totalMemoWords: 940,
        totalMemoSeconds: 290,
        totalTalkingSeconds: 3390,
        totalCapturedWords: 22140,
        totalMeetings: 31,
        totalMeetingWords: 8750,
        totalMeetingSeconds: 18400,
        averageWordsPerMinute: 148,
        estimatedMinutesSaved: 278,
        streakDays: 6,
        longestStreakDays: 14,
        currentLevelName: "Wordsmith",
        currentLevelNumber: 4,
        levelProgress: 0.6,
        wordsToNextLevel: 1580,
        nextLevelName: "Narrator",
        topApps: [
          { id: "com.tinyspeck.slackmacgap", appName: "Slack", bundleId: "com.tinyspeck.slackmacgap", dictationCount: 94, wordCount: 5400, durationSeconds: 1320, shareOfSpeakingTime: 0.43 },
          { id: "company.thebrowser.dia", appName: "Dia", bundleId: "company.thebrowser.dia", dictationCount: 62, wordCount: 4100, durationSeconds: 980, shareOfSpeakingTime: 0.32 },
        ],
        meetingApps: [{ id: "google-meet", appName: "Google Meet", meetingCount: 24, durationSeconds: 14200 }],
        // A week, oldest first, ending today (Swift sends seven days).
        dailyActivity: [380, 0, 520, 910, 240, 420, 610].map((speakingSeconds, i, week) => {
          const d = new Date();
          d.setHours(0, 0, 0, 0);
          d.setDate(d.getDate() - (week.length - 1 - i));
          const isToday = i === week.length - 1;
          return {
            day: d.toISOString(),
            label: isToday ? "Today" : d.toLocaleDateString("en-US", { weekday: "short" }),
            speakingSeconds,
            words: Math.round(speakingSeconds * 2.8),
            dictations: Math.round(speakingSeconds / 25),
            meetings: i % 3 === 0 ? 1 : 0,
          };
        }),
      } satisfies InsightsSnapshot;
    }
    case "privacy.excludedApps":
      return mockExcluded;
    case "privacy.addExcludedApp": {
      const { bundleId } = params as { bundleId: string };
      mockExcluded = {
        excluded: [...mockExcluded.excluded, { bundleId, name: bundleId }],
        runningApps: mockExcluded.runningApps.filter((a) => a.bundleId !== bundleId),
      };
      return mockExcluded;
    }
    case "privacy.removeExcludedApp": {
      const { bundleId } = params as { bundleId: string };
      mockExcluded = { ...mockExcluded, excluded: mockExcluded.excluded.filter((a) => a.bundleId !== bundleId) };
      return mockExcluded;
    }
    case "memory.status":
      return mockMemory;
    case "memory.rebuild":
    case "memory.resume":
      mockMemory = {
        ...mockMemoryIndexed,
        workspaceGeneration: mockMemory.workspaceGeneration,
        lastReconciledAt: new Date().toISOString(),
      };
      return mockMemory;
    case "memory.clearAndPause":
      mockMemory = {
        ...mockMemoryIndexed,
        state: "paused",
        workspaceGeneration: mockMemory.workspaceGeneration + 1,
        countsBySourceType: { meeting: 0, dictation: 0, memo: 0, total: 0 },
        chunkCount: 0,
        mentionCount: 0,
        claimCounts: { total: 0, open: 0, drifting: 0, completed: 0 },
      };
      return mockMemory;
    case "onboarding.state":
      return mockOnboarding;
    case "onboarding.setStep": {
      const { step } = params as { step: string };
      if (!["welcome", "permissions", "practice", "done"].includes(step)) throw new Error(`Unknown onboarding step ${step}`);
      return setOnboarding({ ...mockOnboarding, step: step as OnboardingSnapshot["step"] });
    }
    case "onboarding.requestPermission": {
      // The preview grants at once, as if the user flipped the switch.
      const { kind } = params as { kind: "microphone" | "accessibility" | "inputMonitoring" };
      const p = mockOnboarding.permissions;
      return setOnboarding({
        ...mockOnboarding,
        availableMics: kind === "microphone" && mockOnboarding.availableMics.length === 0 ? mockMics : mockOnboarding.availableMics,
        permissions: {
          ...p,
          microphone: kind === "microphone" ? true : p.microphone,
          microphoneNotDetermined: kind === "microphone" ? false : p.microphoneNotDetermined,
          accessibility: kind === "accessibility" ? true : p.accessibility,
          accessibilityPromptFired: kind === "accessibility" ? true : p.accessibilityPromptFired,
          inputMonitoring: kind === "inputMonitoring" ? true : p.inputMonitoring,
          inputMonitoringPromptFired: kind === "inputMonitoring" ? true : p.inputMonitoringPromptFired,
        },
      });
    }
    case "onboarding.selectTrigger": {
      const { trigger } = params as { trigger: string };
      const opt = mockOnboarding.triggerOptions.find((o) => o.id === trigger);
      if (!opt) throw new Error(`Invalid hotkey trigger ${trigger}`);
      return setOnboarding({ ...mockOnboarding, triggerKey: trigger, triggerKeyLabel: opt.label, fnFallbackReason: trigger === "fn" ? mockOnboarding.fnFallbackReason : null });
    }
    case "onboarding.selectMic": {
      const { selection } = params as { selection: string };
      return setOnboarding({ ...mockOnboarding, selectedMic: selection, lastFailureWasMicrophoneStart: false });
    }
    case "onboarding.skipPractice":
      return setOnboarding({ ...mockOnboarding, practiceOutcome: mockOnboarding.practiceOutcome ?? "skipped" });
    case "onboarding.downloadModel": {
      const started = setOnboarding({ ...mockOnboarding, skipReason: null, model: { ...mockOnboarding.model, isDownloading: true, progress: 0, error: null, statusText: "Downloading Parakeet v3…" } });
      void simulateDownload(
        (progress, phase) => setOnboarding({ ...mockOnboarding, model: { ...mockOnboarding.model, isDownloading: phase === "download", progress, statusText: phase === "download" ? "Downloading Parakeet v3…" : "Loading model…" } }),
        () => setOnboarding({ ...mockOnboarding, model: { ...mockOnboarding.model, ready: true, isDownloading: false, progress: 1, statusText: null, error: null } }),
      );
      return started;
    }
    case "onboarding.finish":
      return { ok: true };
    case "import.sources":
      return [
        { id: "zoomLocal", name: "Zoom recordings", kind: "meetings", available: true, detail: "6 on this Mac, transcribed here", needsKey: false, bundleId: "us.zoom.xos" },
        { id: "wisprFlow", name: "Wispr Flow", kind: "dictations", available: true, detail: "4,676 dictations on this Mac", needsKey: false, bundleId: "com.electron.wispr-flow" },
        { id: "aquaVoice", name: "Aqua Voice", kind: "dictations", available: true, detail: "Dictation history", needsKey: true, bundleId: null },
        { id: "fireflies", name: "Fireflies", kind: "meetings", available: true, detail: "Meetings and transcripts", needsKey: true, bundleId: null },
        { id: "granola", name: "Granola", kind: "meetings", available: true, detail: "Notes, summaries and transcripts", needsKey: true, bundleId: "com.granola.app" },
      ];
    case "import.run": {
      const p = params as { source: string; apiKey?: string };
      const total = p.source === "granola" ? 48 : p.source === "fireflies" ? 12 : p.source === "zoomLocal" ? 6 : 4676;
      const id = p.source as ImportSource["id"];
      if (p.source === "wisprFlow" || p.source === "zoomLocal" || p.apiKey === "good") {
        if (p.source !== "wisprFlow" && p.source !== "zoomLocal") for (let i = 0; i < 3; i++) { window.__resonantPush?.("import.progress", { source: id, phase: "listing", done: (i + 1) * 16, total: null }); await new Promise((r) => setTimeout(r, 120)); }
        for (let i = 0; i <= 4; i++) { window.__resonantPush?.("import.progress", { source: id, phase: p.source === "wisprFlow" ? "saving" : p.source === "zoomLocal" ? "transcribing" : "fetching", done: Math.round((total * i) / 4), total }); await new Promise((r) => setTimeout(r, Number(new URLSearchParams(location.search).get("slow") ?? 150))); }
      } else await new Promise((r) => setTimeout(r, 300));
      const names: Record<string, string> = { fireflies: "Fireflies", granola: "Granola", aquaVoice: "Aqua Voice" };
      if (names[p.source] && p.apiKey !== "good") throw new Error(`${names[p.source]} didn’t accept that key. Check it and try again.`);
      return p.source === "fireflies" ? { imported: 12, skipped: 0 } : p.source === "granola" ? { imported: 48, skipped: 0 } : p.source === "zoomLocal" ? { imported: 6, skipped: 0 } : { imported: 4676, skipped: 0 };
    }
    case "meetings.startRoom":
      return mockMeetings();
    case "meetings.keepRecording":
      return mockMeetings();
    case "calendar.state":
    case "calendar.connect":
      return { status: "authorized", eventsToday: mockMeetings().events.length, accounts: [{ title: "thomas@gmail.com", kind: "google", calendars: 4 }, { title: "iCloud", kind: "icloud", calendars: 2 }] } satisfies CalendarState;
    case "calendar.openAccounts":
      return { ok: true };
    case "meetings.detail":
      return mockMeetingDetail((params as { id: string }).id);
    case "meetings.openInCalendar":
    case "meetings.revealFile":
    case "meetings.openAudio":
      return { ok: true };
    case "meetings.captureScreenNow": {
      const rawLabel =
        params && typeof params === "object" && "label" in params
          ? Reflect.get(params, "label")
          : undefined;
      const labelText = typeof rawLabel === "string" ? rawLabel.trim() : "";
      const scene = {
        id: `sc-${Date.now()}`,
        startedAtSeconds: 150,
        endedAtSeconds: 150,
        dwellSeconds: 0,
        presenter: "Sara Lindqvist",
        captureSource: "manual" as const,
        appName: "Google Meet",
        kind: "slide" as const,
        title: labelText || "Onboarding Drop-Off Funnel",
        ocrText: "Step 2 Mic Permission: 34% drop-off\nAction: Add live input meter before first capture",
        visualSummary: "Funnel chart showing sharpest user drop-off during microphone permission setup.",
        keyPoints: ["34% drop-off at microphone setup", "Live level meter targets +18% activation"],
        entities: { urls: [], filesAndTickets: ["ENG-412"], metrics: ["34%", "+18%"], terms: ["Mic"] },
        changeScore: 1,
        frameCount: 1,
        hasThumbnail: true,
      };
      mockCapturedScenes = [...mockCapturedScenes, scene];
      queueMicrotask(() => window.__resonantPush?.("meeting.changed", null));
      return { ok: true, scene };
    }
    case "meetings.screenImage": {
      const transparentPng = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAoAAAAKCAIAAAACUFjqAAAAFklEQVR42mNgGAWjYBSMAggAAAQQAAHpAAH5h0yPAAAAAElFTkSuQmCC";
      return { dataUrl: transparentPng };
    }
    case "meetings.requestScreenPermission":
      mockFullSettings = { ...mockFullSettings, screenRecordingAuthorized: true };
      return { authorized: true };
    case "meetings.setScreenCapturePaused": {
      const pausedVal =
        params && typeof params === "object" && "paused" in params
          ? Boolean(Reflect.get(params, "paused"))
          : false;
      mockLive.screenCapturePaused = pausedVal;
      queueMicrotask(() => window.__resonantPush?.("meeting.changed", null));
      return { ok: true, paused: pausedVal };
    }
    case "icons.domains":
      return {};
    case "icons.people":
      return mockPeopleAvatarsFor(params);
    case "meetings.pause":
      mockLive.paused = !mockLive.paused;
      return mockMeetings();
    case "meetings.selectMic":
      mockLive.micUid = (params as { uid: string | null }).uid;
      return mockMeetings();
    case "meetings.recipes":
      return [...mockAskRecipes];
    case "meetings.saveRecipe": {
      const p = (params ?? {}) as { id?: string; title: string; prompt: string };
      const title = p.title.trim();
      const prompt = p.prompt.trim();
      if (!title || !prompt) throw new Error("Enter both a template title and prompt.");
      const idx = p.id ? mockAskRecipes.findIndex((r) => r.id === p.id && !r.isBuiltIn) : -1;
      if (idx >= 0) {
        mockAskRecipes[idx] = { ...mockAskRecipes[idx], title, prompt };
      } else {
        mockAskRecipes = [...mockAskRecipes, { id: `ask_${Date.now()}`, title, prompt, isBuiltIn: false }];
      }
      queueMicrotask(() => window.__resonantPush?.("meeting.changed", null));
      return [...mockAskRecipes];
    }
    case "meetings.deleteRecipe": {
      const p = (params ?? {}) as { id: string };
      mockAskRecipes = mockAskRecipes.filter((r) => r.id !== p.id || r.isBuiltIn);
      queueMicrotask(() => window.__resonantPush?.("meeting.changed", null));
      return [...mockAskRecipes];
    }
    case "meetings.ask": {
      const p = (params ?? {}) as { question?: string; recipe?: string; meetingId?: string };
      await new Promise((r) => setTimeout(r, p.meetingId ? 650 : 250));
      return mockAsk(p);
    }
    case "settings.get":
      return mockSettings;
    case "settings.set": {
      const p = params as { key: keyof QuickSettings; value: boolean };
      mockSettings = { ...mockSettings, [p.key]: p.value };
      mockFullSettings = {
        ...mockFullSettings,
        [p.key]: p.value,
        ...(p.key === "dictationAtBottom"
          ? { dictationIndicatorStyle: p.value ? "bottomPill" : "notch" }
          : {}),
      };
      return mockSettings;
    }
    case "backup.exportLocal":
      return {
        ok: true,
        cancelled: false,
        path: "/Users/example/Desktop/Resonant-Backup.resonantbackup",
        entryCount: 4,
        byteSize: 1024,
        message: "Exported 4 dictionary entries to Resonant-Backup.resonantbackup.",
      };
    case "backup.importLocal":
      return {
        ok: true,
        cancelled: false,
        path: "/Users/example/Desktop/Resonant-Backup.resonantbackup",
        entryCount: 4,
        message: "Restored settings and 4 dictionary entries from Resonant-Backup.resonantbackup.",
      };
    case "support.submit": {
      const p = (params ?? {}) as { includeDiagnostics?: boolean };
      return {
        ok: true,
        ticketId: "sup_mock_001",
        state: "webhook_dispatched",
        t3Dispatched: true,
        diagnosticsAttached: p.includeDiagnostics !== false,
      };
    }
    case "icons.native": {
      // Outside the Mac app there are no installed-app icons, so brand glyphs show.
      // Screenshot tooling may preload real icons on window.__mockNativeIcons.
      const all = (window as unknown as { __mockNativeIcons?: Record<string, string> }).__mockNativeIcons ?? {};
      const ids = (params as { bundleIds: string[] }).bundleIds;
      return Object.fromEntries(ids.filter((id) => all[id]).map((id) => [id, all[id]]));
    }
    default:
      return { ok: true };
  }
}

function mockMeetingDetail(id: string): MeetingDetail {
  const item = MOCK_SNAPSHOT.items.find((i) => i.id === id);
  const start = item?.date ?? new Date().toISOString();
  const dur = item?.durationSeconds ?? 1800;
  const end = new Date(new Date(start).getTime() + dur * 1000).toISOString();
  return {
    id, title: item?.title || "Weekly product sync", startedAt: start, endedAt: end,
    scheduledStart: start, scheduledEnd: end, durationSeconds: dur, wordCount: item?.wordCount ?? 4210,
    appName: item?.appName ?? "Google Meet", conferencingURL: "https://meet.google.com/abc-defg-hij",
    organizer: "Sara Lindqvist", people: item?.people ?? [{ name: "Sara Lindqvist", email: "sara@linear.app" }, { name: "Nik Patel", email: "nik@vercel.com" }],
    calendarName: "Work", location: "Room 4.12, Torstraße 109, Berlin", calendarAccount: "Google", isRecurring: true,
    canOpenInCalendar: true, canOpenInGoogle: true,
    summary: "The team agreed the onboarding drop-off is at the microphone step. Nik will ship a live level meter before the first dictation; Sara will rewrite the permission copy.",
    enhancedNotes: "## Decisions\n- Ship the level meter before the first dictation\n- Keep the permission step, rewrite its copy\n\n## Open questions\n- Do we need a skip button on the mic step?",
    userNotes: "mic step = main drop-off\nask Sara re copy", postMeetingNotes: null,
    actionItems: [
      { text: "Send the onboarding draft to Sara", owner: "You", due: "Friday", done: false, seconds: 95 },
      { text: "Add the live level meter before the first dictation", owner: "Nik", due: null, done: true, seconds: 30 },
    ],
    bookmarks: [{ label: "Drop-off numbers", seconds: 140 }],
    transcript: "**Sara** (0:00) <!-- speaker:remote-1 -->\nOkay, let's start with the onboarding numbers.\n\n**You** (0:12) <!-- speaker:me -->\nWe lose about a third of people at the microphone step.\n\n**Nik** (0:30) <!-- speaker:remote-2 -->\nShip the level meter before the first dictation. People don't trust a silent mic.\n\n**You** (1:35) <!-- speaker:me -->\nI will send the onboarding draft to Sara by Friday.\n\n**Sara** (2:20) <!-- speaker:remote-1 -->\nThe risk is people quitting at the microphone step.",
    hasRefinedTranscript: false, hasAudio: true, folderId: null, pinned: false, templateId: "default", speakerAliases: {},
    speakerStatuses: [
      { speakerKey: "remote-1", state: "confirmed", displayName: "Sara", email: "sara@linear.app", confidence: 0.91, voiceKnown: true, reason: "Voice remembered" },
      { speakerKey: "remote-2", state: "suggested", displayName: "Nik", email: "nik@vercel.com", confidence: 0.68, voiceKnown: true, reason: "Voice match" },
    ],
    voiceIdEnabled: mockFullSettings.meetingVoiceprintLearningEnabled !== false,
    meetingTagsEnabled: Boolean(mockFullSettings.labsMeetingTagsEnabled),
    appleNotesSynced: mockAppleNotesSyncedIds.has(id) || mockAppleNotes.enabled,
    enhancedNotesEngine: mockEnhancedEngineByMeeting[id] ?? mockResolve("meetings").label,
    isEnhancingNotes: false,
    canContinue: true,
    screenScenes: [
      {
        id: "sc-demo-1",
        startedAtSeconds: 22,
        endedAtSeconds: 95,
        dwellSeconds: 73,
        presenter: "Sara Lindqvist",
        captureSource: "remote_share",
        appName: "Google Meet",
        kind: "dashboard",
        title: "Onboarding Activation Funnel — Q3",
        ocrText: "Mic step drop-off: 34%\nFirst dictation completion: 61% -> 82% target\nTracking ticket ENG-412\nhttps://metrics.internal/onboarding",
        visualSummary: "Bar breakdown comparing drop-off per onboarding step, peaking at the silent mic permission modal.",
        keyPoints: [
          "34% drop-off occurs before first dictation completes",
          "Adding live waveform feedback projected to recover +18%"
        ],
        entities: {
          urls: ["https://metrics.internal/onboarding"],
          filesAndTickets: ["ENG-412"],
          metrics: ["34%", "61%", "82%", "+18%"],
          terms: ["Onboarding", "Dictation"]
        },
        changeScore: 0.72,
        frameCount: 2,
        hasThumbnail: true,
      },
      ...mockCapturedScenes,
    ],
  };
}
