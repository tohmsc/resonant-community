// Mock bridge for the Vite dev server and the design canvas.
//
// Only `call()` in bridge.ts loads this, through a dynamic import behind
// `import.meta.env.DEV`, so none of it (sample people, emails, meetings)
// ships in the production bundle (WebUIBundle/index.html).

import type {
  AIBYOKProvider,
  AIEngineResolution,
  AIStatus,
  AITestResult,
  AIUpdate,
  AskAnswer,
  CalendarState,
  DictionaryEntry,
  FeedItem,
  FullSettings,
  HomeSnapshot,
  ImportSource,
  MCPCheck,
  MCPClientInfo,
  MCPStatus,
  MeetingDetail,
  MeetingsToday,
  ModelsSnapshot,
  PersonSummary,
  CompanySummary,
  QuickSettings,
  Suggestion,
  VaultInfo,
} from "./bridge";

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
  counts: { dictation: 214, meeting: 31, memo: 12 },
  isRecording: dictating,
  recordingStartedAt: dictating ? new Date(Date.now() - 4200).toISOString() : null,
  activeMicName: dictating ? "MacBook Pro Microphone" : null,
  activeAudioSource: dictating ? "dictation" : null,
  items: [
    { id: "1", kind: "dictation", title: "", text: "Ship phase five once the paste rollback guard is green, then cut the beta.", date: today(14, 32), appName: "Slack", bundleId: "com.tinyspeck.slackmacgap", url: null, durationSeconds: 9, wordCount: 21 },
    { id: "2", kind: "meeting", title: "Weekly with Nik — onboarding drop-off", text: "Biggest drop is still step three.", date: today(13, 58), appName: "Google Meet", bundleId: null, url: null, durationSeconds: 2460, wordCount: 5210, people: [{ name: "Nik Weber", email: "nik@speedinvest.com" }, { name: "Sara Kim", email: "sara@speedinvest.com" }, { name: "Thomas", email: "thomas@supercenter.app" }] },
    { id: "3", kind: "dictation", title: "", text: "Running ten minutes late, start without me and I'll catch up on the notes.", date: today(13, 2), appName: "WhatsApp", bundleId: "net.whatsapp.WhatsApp", url: null, durationSeconds: 5, wordCount: 15 },
    { id: "4", kind: "dictation", title: "", text: "Hi Jev, attaching the sanitized diagnostic report from this morning.", date: today(12, 40), appName: "Google Chrome", bundleId: "com.google.Chrome", url: "https://mail.proton.me/u/0/inbox", durationSeconds: 8, wordCount: 17 },
    { id: "5", kind: "dictation", title: "", text: "Conductor workspaces should start from origin main, not the local branch.", date: today(12, 10), appName: "Dia", bundleId: "company.thebrowser.dia", url: "https://linear.app/resonant/issue/RES-412", durationSeconds: 6, wordCount: 14 },
    { id: "6", kind: "dictation", title: "", text: "Can you send me the signed copy when you get a sec?", date: today(11, 52), appName: "Signal", bundleId: "org.whispersystems.signal-desktop", url: null, durationSeconds: 4, wordCount: 12 },
    { id: "7", kind: "memo", title: "The mark is the watermark on every dictation", text: "Walking note about the brand.", date: today(11, 47), appName: null, bundleId: null, url: null, durationSeconds: 134, wordCount: 310 },
    { id: "8", kind: "dictation", title: "", text: "Landing Friday, dinner Saturday works.", date: today(10, 15), appName: "Telegram", bundleId: "ru.keepcoder.Telegram", url: null, durationSeconds: 3, wordCount: 6 },
    { id: "9", kind: "meeting", title: "Investor update — Q4", text: "", date: today(9, 0), appName: "Zoom", bundleId: null, url: null, durationSeconds: 1800, wordCount: 4100, people: [{ name: "Nik Weber", email: "nik@speedinvest.com" }, { name: "Lena Ortiz", email: "lena@oldendorff.com" }, { name: "Thomas", email: "thomas@supercenter.app" }] },
    { id: "10", kind: "meeting", title: "Design review — monochrome canvas", text: "", date: yesterday(16, 0), appName: "Teams", bundleId: null, url: null, durationSeconds: 1800, wordCount: 3900, people: [{ name: "Lena Ortiz", email: "lena@oldendorff.com" }, { name: "Marc Ruiz", email: "marc@oldendorff.com" }, { name: "Sara Lindqvist", email: "sara@linear.app" }, { name: "Paula Chen", email: "paula@stripe.com" }, { name: "Thomas", email: "thomas@supercenter.app" }] },
    { id: "11", kind: "dictation", title: "", text: "Move the hole into the notch and keep the dot rings as the mark.", date: yesterday(11, 20), appName: "Claude", bundleId: "com.anthropic.claudefordesktop", url: null, durationSeconds: 7, wordCount: 15 },
    { id: "12", kind: "dictation", title: "", text: "Thanks for the intro, looping in Sara.", date: yesterday(10, 5), appName: "Mail", bundleId: "com.apple.mail", url: null, durationSeconds: 3, wordCount: 7 },
  ],
};

const minutesFromNow = (m: number) => new Date(Date.now() + m * 60_000).toISOString();

const mockLive = { paused: false, micUid: null as string | null, recordingOverride: false };
const mockMics = [{ uid: "builtin", name: "MacBook Pro Microphone" }, { uid: "airpods", name: "AirPods Pro" }, { uid: "shure", name: "Shure MV7+" }];

function mockMeetings(): MeetingsToday {
  const q = new URLSearchParams(location.search);
  const live = mockLive.recordingOverride ? "recording" : q.get("live");
  const activeMicUid = mockLive.micUid ?? "builtin";
  const micName = mockMics.find((m) => m.uid === activeMicUid)?.name ?? "MacBook Pro Microphone";
  return {
    calendarAccess: true,
    live: live === "recording"
      ? { phase: "recording", title: "Weekly with Nik — onboarding drop-off", appName: "Google Meet", startedAt: minutesFromNow(-12.1),
          status: mockLive.paused ? "Paused" : "Recording locally", micName, audioHealth: null,
          paused: mockLive.paused, activeSeconds: 726, clockStartedAt: minutesFromNow(-12.1), mics: mockMics, micUid: mockLive.micUid, activeMicUid, eventId: "e2",
          notes: "- Mic step is where people drop\n- Show the live level before the first dictation" }
      : live === "processing"
        ? { phase: "processing", title: "Weekly with Nik — onboarding drop-off", appName: "Google Meet", startedAt: null, status: "Writing up",
            processing: [{ title: "Finishing transcript", state: "complete" }, { title: "Naming speakers", state: "active" }, { title: "Summary and actions", state: "pending" }] }
        : live === "detecting"
          ? { phase: "detecting", title: "Weekly with Nik — onboarding drop-off", appName: "Google Meet", startedAt: null, canStartRoomMode: true, detectUrl: "https://meet.google.com/abc-defg-hij" }
          : null,
    events: [
      { id: "e1", title: "Investor update — Q4", start: minutesFromNow(-300), end: minutesFromNow(-270), url: "https://zoom.us/j/123", attendees: 6 },
      { id: "e2", title: "Weekly with Nik — onboarding drop-off", start: minutesFromNow(live ? -12 : 6), end: minutesFromNow(live ? 18 : 36), url: "https://meet.google.com/abc-defg-hij", attendees: 4 },
      { id: "e3", title: "Design review — monochrome canvas", start: minutesFromNow(95), end: minutesFromNow(125), url: "https://teams.microsoft.com/l/meetup-join/1", attendees: 3 },
      { id: "e4", title: "Coffee with Sara", start: minutesFromNow(180), end: minutesFromNow(210), url: null, attendees: 1 },
    ],
  };
}

// ── mock organization (mirrors WebUIBridge.organize; Swift is the source of truth) ──
const q = new URLSearchParams(location.search);
// Mirrors main's MeetingFolderStore: built-in folders, meetings only, one folder each.
const BUILT_INS = [
  { id: "one_on_ones", name: "1:1s", itemIDs: [] as string[], builtIn: true },
  { id: "engineering", name: "Product & Eng", itemIDs: [] as string[], builtIn: true },
  { id: "customers", name: "Customers", itemIDs: [] as string[], builtIn: true },
  { id: "leadership", name: "Team & Strategy", itemIDs: [] as string[], builtIn: true },
];
const mockDeletedIds = new Set<string>();
const mockOrg: { folders: { id: string; name: string; itemIDs: string[]; builtIn?: boolean }[]; tags: Record<string, string[]> } = q.has("organized")
  ? { folders: [...BUILT_INS.map((f) => ({ ...f, itemIDs: f.id === "leadership" ? ["10"] : [] })), { id: "f-speed", name: "Speedinvest", itemIDs: ["2"] }], tags: { "2": ["onboarding"], "9": ["investors", "q4"], "7": ["brand"] } }
  : { folders: BUILT_INS.map((f) => ({ ...f, itemIDs: [] })), tags: {} };
const PERSONAL = new Set(["gmail.com", "outlook.com", "icloud.com", "proton.me", "yahoo.com", "hey.com"]);
const OWN = new Set(["supercenter.app"]);
const domainOf = (e: string | null) => (e && e.includes("@") ? e.split("@")[1].toLowerCase() : null);
const company = (d: string) => d.split(".").slice(-2, -1)[0].replace(/(^|-)(\w)/g, (_m, sep, c) => (sep ? " " : "") + c.toUpperCase());
const mockAutoFiled = new Set<string>();
function mockOrganize(): HomeSnapshot {
  const items = MOCK_SNAPSHOT.items
    .filter((it) => !mockDeletedIds.has(it.id))
    .map((it) => ({ ...it, folderIds: mockOrg.folders.filter((f) => f.itemIDs.includes(it.id)).map((f) => f.id), tags: mockOrg.tags[it.id] ?? [], suggestions: [] as Suggestion[] }));
  const doms = (it: FeedItem) => new Set((it.people ?? []).map((p) => domainOf(p.email)).filter((d): d is string => !!d && !PERSONAL.has(d) && !OWN.has(d)));
  // Auto-filing (MeetingAutoFiler): an unfiled meeting goes to the folder named after its company, once.
  for (const it of items) {
    if (it.kind !== "meeting" || it.folderIds.length || mockAutoFiled.has(it.id)) continue;
    const folder = [...doms(it)].map((d) => mockOrg.folders.find((f) => f.name.trim().toLowerCase() === company(d).toLowerCase())).find(Boolean);
    if (!folder) continue;
    folder.itemIDs.push(it.id); it.folderIds = [folder.id]; mockAutoFiled.add(it.id);
  }
  for (const it of items) {
    if (it.kind !== "meeting" || it.folderIds.length) continue;
    const mine = doms(it);
    const hits = mockOrg.folders.filter((f) => !f.itemIDs.includes(it.id)).map((f) => {
      const shared = f.itemIDs.flatMap((id) => [...doms(items.find((x) => x.id === id) ?? it)].filter((d) => mine.has(d)));
      return { f, n: shared.length, d: shared[0] };
    }).filter((h) => h.n > 0).sort((a, b) => b.n - a.n);
    if (hits.length) it.suggestions = hits.slice(0, 2).map((h) => ({ kind: "folder", folderID: h.f.id, name: h.f.name, reason: `${h.n === 1 ? "1 meeting" : h.n + " meetings"} with ${h.d} ${h.n === 1 ? "is" : "are"} here` }));
    else { const d = [...mine][0]; if (d && !it.folderIds.length && !mockOrg.folders.some((f) => f.name.toLowerCase() === company(d).toLowerCase())) it.suggestions = [{ kind: "newFolder", folderID: null, name: company(d), reason: `People from ${d} are in this meeting` }]; }
  }
  const people = new Map<string, PersonSummary>();
  for (const it of items) for (const p of it.people ?? []) {
    if (!p.email || OWN.has(domainOf(p.email) ?? "")) continue;
    const e = people.get(p.email);
    people.set(p.email, e ? { ...e, count: e.count + 1 } : { key: p.email, name: p.name ?? p.email, email: p.email, domain: domainOf(p.email), count: 1, lastAt: it.date });
  }
  const companies = new Map<string, CompanySummary & { keys: Set<string> }>();
  for (const it of items) {
    if (it.kind !== "meeting") continue;
    for (const d of doms(it)) {
      const c = companies.get(d) ?? { domain: d, name: company(d), count: 0, people: 0, lastAt: it.date, keys: new Set<string>() };
      c.count += 1;
      (it.people ?? []).forEach((p) => { if (domainOf(p.email) === d && p.email) c.keys.add(p.email); });
      c.people = c.keys.size;
      if (it.date > c.lastAt) c.lastAt = it.date;
      companies.set(d, c);
    }
  }
  const tagCounts = new Map<string, number>();
  Object.entries(mockOrg.tags).forEach(([id, ts]) => {
    if (!mockDeletedIds.has(id)) ts.forEach((t) => tagCounts.set(t, (tagCounts.get(t) ?? 0) + 1));
  });
  return {
    ...MOCK_SNAPSHOT, items,
    folders: mockOrg.folders.map((f) => ({ id: f.id, name: f.name, count: f.itemIDs.filter((id) => !mockDeletedIds.has(id)).length, builtIn: !!f.builtIn })),
    people: [...people.values()].sort((a, b) => b.count - a.count).slice(0, 8),
    companies: [...companies.values()].map(({ keys: _keys, ...c }) => c).sort((a, b) => b.count - a.count || b.lastAt.localeCompare(a.lastAt)).slice(0, 8),
    tags: [...tagCounts].map(([name, count]) => ({ name, count })).sort((a, b) => b.count - a.count),
  };
}
function mockOrgApply(method: string, p: Record<string, unknown>): unknown {
  if ((method === "org.addToFolder" || method === "org.removeFromFolder" || method === "org.createFolder") && p.itemId) mockAutoFiled.add(String(p.itemId));
  const f = (id: unknown) => mockOrg.folders.find((x) => x.id === id);
  const isMeeting = (id: unknown) => MOCK_SNAPSHOT.items.some((i) => i.id === id && i.kind === "meeting");
  const file = (itemId: string, folderId: string | null) => {
    if (!isMeeting(itemId)) throw new Error("Only meetings go in folders. Use tags for memos and dictations.");
    mockOrg.folders.forEach((x) => { x.itemIDs = x.itemIDs.filter((i) => i !== itemId); });
    if (folderId) f(folderId)?.itemIDs.push(itemId);
  };
  switch (method) {
    case "org.createFolder": {
      const name = String(p.name ?? "").trim().replace(/\s+/g, " ");
      if (!name) throw new Error("Give the folder a name.");
      if (mockOrg.folders.some((x) => x.name.toLowerCase() === name.toLowerCase())) throw new Error(`A folder called “${name}” already exists.`);
      const folder = { id: "f-" + Math.random().toString(36).slice(2, 8), name, itemIDs: [] as string[] };
      mockOrg.folders.push(folder);
      if (p.itemId) file(String(p.itemId), folder.id);
      return { ok: true, folderId: folder.id };
    }
    case "org.renameFolder": { const x = f(p.folderId); if (x) x.name = String(p.name).trim(); return { ok: true }; }
    case "org.deleteFolder": if (f(p.folderId)?.builtIn) throw new Error("Built-in folders can’t be deleted. You can rename them."); mockOrg.folders = mockOrg.folders.filter((x) => x.id !== p.folderId); return { ok: true };
    case "org.addToFolder": file(String(p.itemId), String(p.folderId)); return { ok: true };
    case "org.removeFromFolder": file(String(p.itemId), null); return { ok: true };
    case "org.setTags": { const t = (p.tags as string[]).map((s) => s.replace(/^#+/, "").trim()).filter(Boolean); mockOrg.tags[String(p.itemId)] = [...new Set(t)]; return { ok: true }; }
    case "org.autoTag": {
      const itemId = String(p.itemId ?? "");
      const it = MOCK_SNAPSHOT.items.find((x) => x.id === itemId);
      const existing = mockOrg.tags[itemId] ?? [];
      const suggested = it?.kind === "meeting" ? ["meeting", "notes"] : it?.kind === "memo" ? ["memo"] : it?.appName ? [it.appName.toLowerCase().replace(/\s+/g, "-")] : ["note"];
      const merged = [...new Set([...existing, ...suggested.slice(0, 2)])];
      mockOrg.tags[itemId] = merged;
      return { ok: true, tags: merged };
    }
  }
  return { ok: false };
}

let mockSettings: QuickSettings = { showInDock: true, launchAtLogin: true, betaUpdates: true, dictationAtBottom: false };

const MOCK_MCP_CLIENTS: MCPClientInfo[] = ([
  ["claude-code", "Claude Code", "", true], ["cursor", "Cursor", "com.todesktop.230313mzl4w4u92", true],
  ["vscode", "VS Code", "com.microsoft.VSCode", true], ["chatgpt", "ChatGPT", "com.openai.codex", true], ["codex", "Codex", "", true],
  ["claude-desktop", "Claude Desktop", "com.anthropic.claudefordesktop", true], ["gemini-cli", "Gemini CLI", "", true],
  ["copilot-cli", "GitHub Copilot CLI", "", false], ["windsurf", "Windsurf", "com.exafunction.windsurf", true], ["cline", "Cline", "", true],
  ["antigravity", "Antigravity", "com.google.antigravity", false], ["jetbrains", "JetBrains AI Assistant", "", false, false],
  ["zed", "Zed", "dev.zed.Zed", true, false], ["amp", "Amp", "", false], ["opencode", "OpenCode", "", true], ["qwen-code", "Qwen Code", "", false],
  ["factory", "Factory Droid", "", false], ["goose", "Goose", "", false, false], ["raycast", "Raycast", "com.raycast.macos", true, false],
  ["lm-studio", "LM Studio", "", false], ["warp", "Warp", "dev.warp.Warp-Stable", false], ["perplexity", "Perplexity", "", false, false],
  ["pi", "pi", "", false], ["mistral-vibe", "Mistral Vibe", "", false, false],
] as [string, string, string, boolean, boolean?][]).map(([id, name, bundle, installed, auto]) => ({
  id, name, bundleIds: bundle ? [bundle] : [], installed, auto: auto !== false, configPath: null,
  manualHint: auto === false ? `Open ${name} › Settings › MCP, add a server and paste the command.` : null,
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

let mockFullSettings: FullSettings = {
  showInDock: true,
  launchAtLogin: true,
  betaUpdates: true,
  dictationAtBottom: false,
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
  transcriptionLanguage: "en",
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
  templates: [
    { id: "default", name: "Standard notes" },
    { id: "one_on_one", name: "1:1 check-in" },
    { id: "customer", name: "Customer discovery" },
  ],
  calendarAuthorized: true,
  isLoggedIn: true,
  userEmail: "thomas@supercenter.app",
  userDisplayName: "Thomas",
};

// ── local speech models (FluidAudio 0.18) ───────────────────────────────
// Mirrors WebUIBridge+Models.swift. `?modelError` seeds a failed download so
// the error state can be designed; downloads run on a timer and push
// models.changed like the app does.

const MB = 1_000_000;
const sizeLabel = (bytes: number) => (bytes <= 0 ? "Built-in" : bytes >= 1_000 * MB ? `~${(bytes / (1_000 * MB)).toFixed(1)} GB` : `~${Math.round(bytes / MB)} MB`);
const dictationModel = (id: string, displayName: string, description: string, bytes: number, languages: number, downloaded: boolean, url: string) => ({
  id, displayName, description, sizeBytes: bytes, sizeLabel: sizeLabel(bytes),
  isActive: false, isDownloaded: downloaded, isLoaded: false, isDownloading: false,
  downloadProgress: downloaded ? 1 : 0, statusText: null, error: null as string | null,
  modelUrl: url, supportedLanguageCount: languages, supportsAutoLanguage: languages > 1,
});

const mockModelError = new URLSearchParams(location.search).has("modelError");

let mockModels: ModelsSnapshot = {
  activeDictationModelId: "parakeet-tdt-0.6b-v3",
  isDictationBusy: false,
  dictation: [
    dictationModel("parakeet-tdt-0.6b-v3", "Parakeet v3", "Best accuracy · Apple Neural Engine · ~500 MB", 500 * MB, 18, true, "https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml"),
    dictationModel("parakeet-ultra-0.6b", "Parakeet Ultra", "Higher-accuracy Parakeet · 25 languages · Apple Neural Engine · ~630 MB", 630 * MB, 18, true, "https://huggingface.co/FluidInference/parakeet-ultra-coreml"),
    dictationModel("parakeet-unified-en-1120", "Parakeet Unified (English)", "Best English streaming · transcribes while you speak · Apple Neural Engine", 650 * MB, 1, false, "https://huggingface.co/FluidInference/parakeet-unified-en-coreml"),
    dictationModel("nemotron-streaming-en-1120", "Nemotron Streaming (Beta)", "English · transcribes while you speak · Apple Neural Engine", 650 * MB, 1, false, "https://huggingface.co/FluidInference/nemotron-streaming-coreml"),
    dictationModel("nemotron-unified-multilingual-int8", "Nemotron Unified (Beta)", "25 European languages · transcribes while you speak · Apple Neural Engine", 650 * MB, 25, false, "https://huggingface.co/FluidInference/nemotron-unified-coreml"),
    dictationModel("bark-3.0-clean", "Bark 3.0 Clean (Beta)", "Fast clean English · drops fillers & false starts · Apple Neural Engine · ~440 MB", 440 * MB, 1, false, "https://huggingface.co/FluidInference/bark-3.0-coreml"),
    dictationModel("nemotron-3.5-transcribe-lite", "Nemotron 3.5 Lite (Beta)", "Ultra-fast English · 40 ms word timings · ~1.3 GB", 1_300 * MB, 1, false, "https://huggingface.co/FluidInference/nemotron-3.5-transcribe-lite-coreml"),
    dictationModel("qwen3-asr-0.6b", "Qwen3 ASR", "30 languages · Apple Neural Engine · ~1.7 GB", 1_750 * MB, 30, false, "https://huggingface.co/FluidInference/qwen3-asr-0.6b-coreml"),
    dictationModel("cohere-transcribe-q8", "Cohere Transcribe (Beta)", "14 languages · ANE · ~2 GB", 2_000 * MB, 14, false, "https://huggingface.co/FluidInference/cohere-transcribe-coreml"),
  ].map((m) => (m.id === "parakeet-tdt-0.6b-v3" ? { ...m, isActive: true, isLoaded: true } : m)),
  activeMeetingBackendId: "parakeet",
  isMeetingRecording: false,
  isMeetingDownloading: false,
  meeting: [
    { id: "parakeet", displayName: "Parakeet TDT v3", description: "Best latency (~5 s captions). Shares weights with dictation.", sizeLabel: "~500 MB", isActive: true, isDefault: true, isDownloaded: true, isDownloading: false, downloadProgress: 1, sharesMemory: true, unavailableReason: null, note: null, error: null },
    { id: "parakeetUltra", displayName: "Parakeet Ultra", description: "Higher accuracy across English and 25 languages at Parakeet speed.", sizeLabel: "~630 MB", isActive: false, isDefault: false, isDownloaded: true, isDownloading: false, downloadProgress: 1, sharesMemory: false, unavailableReason: null, note: null, error: null },
    { id: "nemotron35Lite", displayName: "Nemotron 3.5 Transcribe Lite", description: "Ultra-fast English with 40 ms word timings on Apple Silicon.", sizeLabel: "~1.3 GB", isActive: false, isDefault: false, isDownloaded: false, isDownloading: false, downloadProgress: 0, sharesMemory: false, unavailableReason: null, note: null, error: null },
    { id: "qwen3", displayName: "Qwen3 ASR", description: "30 languages with strong multilingual accuracy (~7 s caption lag).", sizeLabel: "~1.7 GB", isActive: false, isDefault: false, isDownloaded: false, isDownloading: false, downloadProgress: 0, sharesMemory: false, unavailableReason: null, note: null, error: null },
    { id: "cohere", displayName: "Cohere Transcribe", description: "14 languages with highest local accuracy on supported languages.", sizeLabel: "~2 GB", isActive: false, isDefault: false, isDownloaded: false, isDownloading: false, downloadProgress: 0, sharesMemory: false, unavailableReason: null, note: "Uses your macOS system locale (falls back to English when unsupported).", error: null },
  ],
  speakers: [
    { id: "room", displayName: "Room speaker model", description: "Separates speakers live during in-person Room Mode meetings.", sizeLabel: "~40 MB", isDownloaded: true, isDownloading: false, downloadProgress: 1, error: null },
    { id: "recording", displayName: "Call & recording speaker model", description: "NVIDIA Nemotron 3. Separates up to 8 speakers on calls and imported recordings.", sizeLabel: "~190 MB", isDownloaded: false, isDownloading: false, downloadProgress: 0, error: mockModelError ? "The download stopped (network connection lost)." : null },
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
];
const aiQ = new URLSearchParams(location.search);
const aiCliFlag = aiQ.get("aiCli");
const mockAI = {
  mode: (aiQ.get("aiMode") ?? "auto") as AIStatus["mode"],
  dictationCleanupEnabled: true,
  useCLIInAuto: aiQ.get("aiCliAuto") === "1",
  appleAvailable: aiQ.get("aiApple") !== "0",
  appleReason: "Turn on Apple Intelligence in System Settings › Apple Intelligence & Siri.",
  byokProvider: "anthropic" as AIBYOKProvider,
  byokModel: "",
  byokBaseUrl: "",
  byokKeys: {
    anthropic: aiQ.get("aiKey") === "1" ? "sk-ant-api03-demo-7Fq2" : "",
    openai: "",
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
  clis: aiCliFlag === "0" || aiCliFlag === "codex" ? [] : ALL_CLIS,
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
  if (mockAI.preferredCLI === "codex") return null;
  return d.find((c) => c.id === "claude") ?? null;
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
      if (task === "dictation") return fallback("Claude Code CLI is reserved for Meetings & Ask so dictation stays instant.");
      const c = mockSelectedCLI();
      return c ? cli(c) : fallback("Claude Code CLI not found — using built-in fallback for now.");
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
        if (!c) return fail("Claude Code CLI (`claude`) was not found on this Mac.");
        return done(`${c.name} (Subscription)`, `${c.name} responded cleanly in zero-tool single-turn mode.`, 900);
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

/** Saved-meeting Ask: grounded answers with citations from mockMeetingDetail's transcript. */
function mockAsk(p: { question?: string; recipe?: string; meetingId?: string }): AskAnswer {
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
      return { question: p.question || "Question", answer: "The team traced the onboarding drop-off to the microphone step [0:12]. Nik’s fix is a live level meter before the first dictation, since people don’t trust a silent mic [0:30].", citations: [C.third, C.meter], engine };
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
      navigator.clipboard?.writeText?.(p.text).catch(() => undefined);
      return { ok: true };
    }
    case "meetings.today":
    case "meetings.record":
    case "meetings.stop":
    case "meetings.dismiss":
      if (method === "meetings.stop") mockLive.recordingOverride = false;
      return mockMeetings();
    case "meetings.joinAndRecord":
      mockLive.recordingOverride = true;
      return mockMeetings();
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
    case "settings.full":
      return mockFullSettings;
    case "settings.update": {
      const p = params as { patch: Partial<Record<string, boolean | string | null>> };
      const next = { ...mockFullSettings, ...p.patch } as FullSettings & Record<string, unknown>;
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
      mockFullSettings = next;
      mockSettings = {
        showInDock: mockFullSettings.showInDock,
        launchAtLogin: mockFullSettings.launchAtLogin,
        betaUpdates: mockFullSettings.betaUpdates,
        dictationAtBottom: mockFullSettings.dictationAtBottom,
      };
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
      return { status: "authorized", eventsToday: 3, accounts: [{ title: "thomas@gmail.com", kind: "google", calendars: 4 }, { title: "iCloud", kind: "icloud", calendars: 2 }] } satisfies CalendarState;
    case "calendar.openAccounts":
      return { ok: true };
    case "meetings.detail":
      return mockMeetingDetail((params as { id: string }).id);
    case "meetings.openInCalendar":
    case "meetings.revealFile":
    case "meetings.openAudio":
      return { ok: true };
    case "icons.domains":
      return {};
    case "meetings.pause":
      mockLive.paused = !mockLive.paused;
      return mockMeetings();
    case "meetings.selectMic":
      mockLive.micUid = (params as { uid: string | null }).uid;
      return mockMeetings();
    case "meetings.recipes":
      return [{ id: "whatDidIMiss", title: "Quick Recap" }, { id: "summarizeKeyDecisions", title: "Key Decisions" }, { id: "extractActionItems", title: "Action Items" }, { id: "objectionsAndRisks", title: "Risks & Blockers" }];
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
      mockFullSettings = { ...mockFullSettings, [p.key]: p.value };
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
    case "support.submit":
      return {
        ok: true,
        ticketId: "sup_mock_001",
        state: "webhook_dispatched",
        t3Dispatched: true,
      };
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
    hasRefinedTranscript: false, hasAudio: true, folderId: null,
  };
}
