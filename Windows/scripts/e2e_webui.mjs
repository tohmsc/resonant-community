import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const require = createRequire(import.meta.url);
let playwrightPkg;
// Playwright stays out of the WebUI lockfile (like CI). `setup_e2e.ps1` installs it
// once into %LOCALAPPDATA%\resonant-pw, which is looked up here by default.
const localPw = process.env.LOCALAPPDATA
  ? path.join(process.env.LOCALAPPDATA, "resonant-pw", "node_modules")
  : null;
for (const candidate of [
  process.env.PLAYWRIGHT_MODULE_PATH,
  localPw && path.join(localPw, "playwright-core"),
  localPw && path.join(localPw, "playwright"),
  "playwright",
  "playwright-core",
].filter(Boolean)) {
  try {
    playwrightPkg = require(candidate);
    break;
  } catch {}
}
if (!playwrightPkg) {
  console.error(
    "Could not resolve playwright or playwright-core. Run Windows/scripts/setup_e2e.ps1 once, or set PLAYWRIGHT_MODULE_PATH.",
  );
  process.exit(1);
}
const { chromium } = playwrightPkg;

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, "..", "..");
const bundlePath = path.join(repoRoot, "Sources", "Resonant", "WebUIBundle", "index.html");
const indicatorPath = path.join(repoRoot, "Windows", "assets", "indicator.html");
const outDir = process.argv[2] || path.join(repoRoot, "Windows", "target", "e2e-webui-screenshots");

fs.mkdirSync(outDir, { recursive: true });

if (!fs.existsSync(bundlePath)) {
  console.error("Missing built WebUI bundle at:", bundlePath);
  process.exit(1);
}
if (!fs.existsSync(indicatorPath)) {
  console.error("Missing indicator.html at:", indicatorPath);
  process.exit(1);
}

const bundleHtml = fs.readFileSync(bundlePath, "utf8");
const indicatorHtml = fs.readFileSync(indicatorPath, "utf8");
const geistFont = fs.readFileSync(path.join(repoRoot, "Windows", "assets", "geist-latin.woff2"));

const server = http.createServer((req, res) => {
  const url = new URL(req.url || "/", "http://127.0.0.1");
  if (url.pathname === "/indicator.html") {
    res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
    res.end(indicatorHtml);
    return;
  }
  // The host serves the pill's font too; without it every indicator capture is in Segoe UI.
  if (url.pathname === "/geist-latin.woff2") {
    res.writeHead(200, { "Content-Type": "font/woff2" });
    res.end(geistFont);
    return;
  }
  res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
  res.end(bundleHtml);
});

await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const { port } = server.address();
const baseUrl = `http://127.0.0.1:${port}`;

function windowsBridgeInitScript() {
  window.__winChromeCalls = [];
  window.__resonantWinChrome = (action) => {
    window.__winChromeCalls.push(action);
    if (action === "maximize") {
      document.documentElement?.classList.toggle("win-maximized");
    }
  };
  const applyPlatformClass = () => document.documentElement?.classList.add("platform-win");
  applyPlatformClass();
  if (!document.documentElement) {
    document.addEventListener("readystatechange", applyPlatformClass, { once: true });
    document.addEventListener("DOMContentLoaded", applyPlatformClass, { once: true });
  }

  const nowIso = new Date().toISOString();
  const earlierIso = new Date(Date.now() - 3600_000).toISOString();
  const settings = {
    showInDock: true,
    launchAtLogin: false,
    betaUpdates: false,
    dictationAtBottom: true,
    dictationIndicatorStyle: "bottomPill",
    glassOnlyIndicators: true,
    labsAllIndicatorsEnabled: false,
    bottomPillLayout: "glass",
    glassOrbSize: "medium",
    glassOrbTint: "clear",
    glassOrbOpacity: 1,
    glassOrbPositionX: 0.5,
    glassOrbPositionY: 0,
    hasHardwareNotch: false,
    hotkeyTrigger: "rightOption",
    hotkeyTriggerLabel: "Right Alt",
    hotkeyTriggerOptions: [
      { id: "fn", label: "Fn" },
      { id: "rightOption", label: "Right Alt" },
      { id: "leftOption", label: "Left Alt" },
      { id: "rightControl", label: "Right Ctrl" },
      { id: "controlOption", label: "Ctrl + Alt" },
      { id: "controlShift", label: "Ctrl + Shift" }
    ],
    hotkeyAlternateTriggers: [],
    hotkeyShortcutsLegend: [
      { id: "dictation", action: "Dictation", prefix: null, keys: ["Right Alt"] },
      { id: "command", action: "Voice command", prefix: null, keys: ["Right Alt", "Shift"] }
    ],
    commandShortcutEnabled: true,
    hotkeyMode: "hold",
    hotkeyHoldLockEnabled: true,
    hotkeyDoubleTapLockEnabled: false,
    liveTranscriptPreviewEnabled: true,
    transcriptionLanguage: "auto",
    primedLanguages: [],
    microphoneSelection: "automatic",
    microphonePriorityUIDs: ["wasapi-mic-1", "wasapi-mic-2"],
    microphoneDeviceNames: {
      "wasapi-mic-1": "Microphone Array (Realtek High Definition Audio)",
      "wasapi-mic-2": "Shure MV7 USB Microphone"
    },
    followSystemMicrophone: false,
    inputDeviceUID: null,
    availableMics: [
      { uid: "wasapi-mic-1", name: "Microphone Array (Realtek High Definition Audio)" },
      { uid: "wasapi-mic-2", name: "Shure MV7 USB Microphone" }
    ],
    resolvedInputDeviceName: "Microphone Array (Realtek High Definition Audio)",
    inputRoutingMessage: "Using Windows default communications input.",
    isLidClosed: false,
    memoLiveTranscriptPreviewEnabled: true,
    saveAudioEnabled: true,
    meetingJoinPromptEnabled: true,
    meetingAutoStartEnabled: true,
    meetingAutoStopEnabled: true,
    meetingUseCalendarHints: false,
    meetingUseSelectedMicrophone: false,
    meetingSaveAudio: true,
    meetingIndicatorStyle: "screenEdge",
    meetingDefaultTemplateID: "topics",
    templates: [
      { id: "topics", name: "Topics" },
      { id: "default", name: "General Summary" },
      { id: "one_on_one", name: "1:1 Check-In" },
      { id: "standup", name: "Daily Standup" }
    ],
    calendarAuthorized: false,
    isLoggedIn: false,
    userEmail: null,
    userDisplayName: "Alex",
    defaultOrbHue: 0.6,
    currentLevelName: "Resonant IV",
    currentLevelNumber: 4,
    currentLevelIndex: 3,
    levelColors: [
      { index: 0, name: "Resonant I", abbreviation: "I", minWords: 0, hue: 0.55, hex: "#64748b", unlocked: true },
      { index: 1, name: "Resonant II", abbreviation: "II", minWords: 1000, hue: 0.58, hex: "#38bdf8", unlocked: true },
      { index: 2, name: "Resonant III", abbreviation: "III", minWords: 5000, hue: 0.60, hex: "#818cf8", unlocked: true },
      { index: 3, name: "Resonant IV", abbreviation: "IV", minWords: 10000, hue: 0.62, hex: "#a78bfa", unlocked: true },
      { index: 4, name: "Resonant V", abbreviation: "V", minWords: 15000, hue: 0.65, hex: "#c084fc", unlocked: false }
    ],
    totalWords: 12480,
    levelProgress: 0.64,
    wordsToNextLevel: 2520,
    currentLevel: 4,
    notchHidden: false,
    notchIdleVisible: true,
    overlayMode: "notch",
    recoverableDictationIssueNoticesEnabled: false,
    dictationOrbHue: 0.6,
    soundsEnabled: true,
    soundsVolume: 0.6,
    copyToClipboardEnabled: false,
    autoSendEnabled: false,
    pasteDeliveryMode: "automatic",
    pauseMediaWhileRecording: false,
    duckSystemAudioWhileRecording: false,
    lowLatencyMode: false,
    hotMicEnabled: false,
    hotWord: "hey resonant",
    autoPunctuationEnabled: true,
    removeFillersEnabled: true,
    removeFalseStartsEnabled: true,
    itnEnabled: true,
    bulletPointsEnabled: false,
    vocabularyBoostEnabled: true,
    polishLevelChat: "clean",
    polishLevelEmail: "clean",
    polishLevelOther: "clean",
    writingStyleRules: [],
    dictationFinishingMode: "balanced",
    selectionTransformEnabled: true,
    emailSignoffName: "Alex",
    emailSignatureEnabled: true,
    cloudPersonalizationExamplesEnabled: false,
    meetingRecordingEnabled: true,
    meetingSummarizationEnabled: true,
    meetingSummaryStyle: "detailedNotes",
    meetingEnhancementMode: "automatic",
    meetingAutoOpenEnhancedNotes: true,
    meetingVoiceprintLearningEnabled: false,
    meetingWebhookEnabled: false,
    meetingWebhookURL: "",
    meetingWebhookSecret: "",
    peopleGravatarLookupEnabled: false,
    historyRetentionDays: 90,
    contextMetadataEnabled: true,
    ambientContextEnabled: true,
    hipaaMode: false,
    crashDiagnosticsEnabled: true,
    analyticsEnabled: true,
    extendedTelemetryEnabled: false,
    localAPIEnabled: true,
    localAPIPort: 19222,
    localAPIRunning: true,
    autoLearnVocabularyEnabled: true,
    aiCommandsEnabled: true,
    aiCommandDefaultBotId: "claude-code",
    aiCommandDefaultFolder: "",
    aiCommandFolderBindings: [],
    welcomeCardsDismissed: []
  };

  const sampleItems = [
    {
      id: "11111111-1111-1111-1111-111111111111",
      kind: "dictation",
      title: "The invoice is $250 for 21 seats at 2:50 p.m.",
      text: "The invoice is $250 for 21 seats at 2:50 p.m. Please send confirmation before Friday.",
      date: nowIso,
      appName: "VS Code",
      bundleId: "win.code.exe",
      url: null,
      durationSeconds: 7,
      wordCount: 16,
      folderPath: null,
      people: [],
      folderIds: [],
      tags: ["billing"],
      suggestions: []
    },
    {
      id: "22222222-2222-2222-2222-222222222222",
      kind: "meeting",
      title: "Windows Parity Launch Review",
      text: "Confirmed WASAPI loopback, DirectML Parakeet TDT v3 inference, and 147 bridge methods.",
      date: earlierIso,
      appName: "Microsoft Teams",
      bundleId: "win.ms-teams.exe",
      url: "https://teams.microsoft.com/l/meetup-join/demo",
      durationSeconds: 1840,
      wordCount: 2430,
      folderPath: null,
      people: [{ name: "Maya Patel", email: "maya@resonant.com", domain: "resonant.com" }],
      folderIds: ["f-eng"],
      tags: ["launch"],
      suggestions: []
    },
    {
      id: "33333333-3333-3333-3333-333333333333",
      kind: "memo",
      title: "Packaging checklist",
      text: "Ship resonant.exe alongside DirectML.dll and PerMonitorV2 manifest.",
      date: earlierIso,
      appName: null,
      bundleId: null,
      url: null,
      durationSeconds: 18,
      wordCount: 11,
      folderPath: null,
      people: [],
      folderIds: [],
      tags: [],
      suggestions: []
    }
  ];

  const handleRpc = (method, params) => {
    switch (method) {
      case "app.ready":
      case "window.drag":
      case "window.zoom":
      case "companion.mode":
        return { ok: true };
      case "home.snapshot":
        return {
          firstName: "Alex",
          wordsToday: 642,
          counts: { dictation: 18, meeting: 4, memo: 6, command: 2 },
          items: sampleItems,
          folders: [{ id: "f-eng", name: "Engineering", count: 4, builtIn: false, lastAt: earlierIso }],
          people: [{ key: "maya@resonant.com", name: "Maya Patel", email: "maya@resonant.com", domain: "resonant.com", count: 4, lastAt: earlierIso }],
          companies: [{ domain: "resonant.com", name: "Resonant", count: 4, peopleCount: 2, lastAt: earlierIso }],
          hiddenPeople: [],
          hiddenCompanies: [],
          tags: [{ name: "launch", count: 2 }, { name: "billing", count: 1 }],
          sidebarOrder: { sections: ["folders", "people", "companies", "tags"], pinned: [] },
          isRecording: false,
          recordingStartedAt: null,
          activeMicName: "Microphone Array (Realtek High Definition Audio)",
          activeAudioSource: "microphone"
        };
      case "settings.full":
      case "settings.all":
        return settings;
      case "settings.quick":
        return {
          showInDock: settings.showInDock,
          launchAtLogin: settings.launchAtLogin,
          betaUpdates: settings.betaUpdates,
          dictationAtBottom: settings.dictationAtBottom
        };
      case "mcp.status":
        return {
          enabled: true,
          active: true,
          scriptPath: "C:\\Program Files\\Resonant\\resonant.exe",
          registeredClients: ["vscode", "claude-code"],
          knownClients: ["claude-code", "claude-desktop", "cursor", "vscode", "codex"],
          installedClients: ["claude-code", "vscode"],
          clients: [
            { id: "vscode", name: "VS Code", bundleIds: ["Code.exe"], installed: true, auto: true, configPath: "%APPDATA%\\Code\\User\\mcp.json", manualHint: null },
            { id: "claude-code", name: "Claude Code", bundleIds: ["claude.exe"], installed: true, auto: true, configPath: "%USERPROFILE%\\.claude.json", manualHint: null }
          ],
          health: "ok",
          lastCheck: {
            serverOK: true,
            toolCount: 25,
            serverDetail: "Local stdio MCP server healthy",
            clients: [
              { id: "vscode", name: "VS Code", state: "ok", detail: "Configured" },
              { id: "claude-code", name: "Claude Code", state: "ok", detail: "Configured" }
            ],
            checkedAt: nowIso
          },
          configJson: "{\n  \"mcpServers\": {\n    \"resonant\": {\n      \"command\": \"resonant.exe\",\n      \"args\": [\"--mcp\"]\n    }\n  }\n}",
          codexToml: "[mcp_servers.resonant]\ncommand = \"resonant.exe\"\nargs = [\"--mcp\"]",
          claudeCliCommand: "claude mcp add resonant -- resonant.exe --mcp"
        };
      case "settings.set":
      case "indicator.setStyle":
        Object.assign(settings, params || {});
        return settings;
      case "meetings.today":
        return {
          calendarAccess: true,
          events: [{ id: "evt-1", title: "Windows QA Sync", start: nowIso, end: nowIso, url: "https://meet.google.com/abc-defg-hij", attendees: 3 }],
          live: {
            phase: "recording",
            title: "Windows Parity Launch Review",
            appName: "Microsoft Teams",
            startedAt: nowIso,
            status: "Listening to mic + system audio",
            audioHealth: "good",
            micName: "Microphone Array (Realtek High Definition Audio)",
            systemAudio: true,
            notes: "- Verify DirectML fallback\n- Run visual tour",
            paused: false,
            activeSeconds: 185,
            clockStartedAt: nowIso,
            canStartRoomMode: false,
            mics: settings.availableMics
          }
        };
      case "meeting.detail":
        return {
          id: "22222222-2222-2222-2222-222222222222",
          title: "Windows Parity Launch Review",
          startedAt: earlierIso,
          endedAt: nowIso,
          scheduledStart: earlierIso,
          scheduledEnd: nowIso,
          durationSeconds: 1840,
          wordCount: 2430,
          appName: "Microsoft Teams",
          conferencingURL: "https://teams.microsoft.com/l/meetup-join/demo",
          organizer: "Maya Patel",
          people: [{ name: "Maya Patel", email: "maya@resonant.com", domain: "resonant.com" }],
          calendarName: "Work",
          location: "Microsoft Teams",
          calendarAccount: "Local ICS",
          isRecurring: false,
          canOpenInCalendar: false,
          canOpenInGoogle: false,
          summary: "Confirmed full Windows parity across STT, WASAPI, Win32 automation, and WebUI.",
          enhancedNotes: "## Architecture\n- **DirectML ONNX Engine**: Parakeet TDT v3 runs locally with CPU fallback [0:42].\n\n## Next Steps\n- [ ] **Alex**: Ship Windows release bundle.",
          userNotes: "Check high-DPI scaling on 125% displays.",
          postMeetingNotes: null,
          actionItems: [{ id: "act-1", text: "Ship Windows release bundle", owner: "Alex", due: "Friday", done: false, seconds: 42 }],
          bookmarks: [{ label: "DirectML benchmark", seconds: 42 }],
          transcript: "**Maya Patel** (0:42)\nParakeet TDT v3 is running cleanly on DirectML and CPU fallback.\n\n**Alex** (1:15)\nI will ship the Windows release bundle on Friday.",
          hasRefinedTranscript: false,
          hasAudio: true,
          folderId: "f-eng",
          pinned: true,
          templateId: "topics",
          speakerAliases: {},
          appleNotesSynced: false
        };
      case "models.list":
        return {
          activeDictationModelId: "parakeet-tdt-0.6b-v3",
          isDictationBusy: false,
          dictation: [
            {
              id: "parakeet-tdt-0.6b-v3",
              displayName: "Parakeet TDT v3",
              description: "Fast 25-language local model on DirectML / CPU ONNX.",
              sizeBytes: 661000000,
              sizeLabel: "~661 MB",
              isActive: true,
              isDownloaded: true,
              isLoaded: true,
              isDownloading: false,
              downloadProgress: 1,
              statusText: "Ready",
              error: null,
              modelUrl: "https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx",
              supportedLanguageCount: 25,
              supportsAutoLanguage: true,
              maker: "nvidia",
              supportedLanguages: ["en", "de", "es", "fr"]
            }
          ],
          activeMeetingBackendId: "parakeet",
          isMeetingRecording: false,
          isMeetingDownloading: false,
          meeting: [
            {
              id: "parakeet",
              displayName: "Parakeet TDT v3",
              description: "Best latency (~5 s captions). Shares weights with dictation.",
              sizeLabel: "~661 MB",
              isActive: true,
              isDefault: true,
              isDownloaded: true,
              isDownloading: false,
              downloadProgress: 1,
              sharesMemory: true,
              unavailableReason: null,
              note: null,
              error: null,
              maker: "nvidia",
              supportedLanguages: ["en", "de", "es", "fr"]
            }
          ],
          speakers: [
            { id: "room", displayName: "Room speaker model", description: "Separates speakers live during in-person meetings.", sizeLabel: "~40 MB", isDownloaded: false, isDownloading: false, downloadProgress: 0, error: null },
            { id: "recording", displayName: "Call & recording speaker model", description: "NVIDIA Sortformer v3 diarization up to 8 speakers.", sizeLabel: "~190 MB", isDownloaded: false, isDownloading: false, downloadProgress: 0, error: null }
          ]
        };
      case "ai.status":
        return {
          mode: "auto",
          dictationCleanupEnabled: true,
          useCLIInAuto: false,
          resolvedDictation: { engineId: "offline", label: "Built-in Local Engine", detail: "100% offline deterministic processing.", isCloud: false, isAvailable: true },
          resolvedMeetings: { engineId: "offline", label: "Built-in Local Engine", detail: "100% offline deterministic notes.", isCloud: false, isAvailable: true },
          appleIntelligence: { available: false, reason: "macOS only" },
          byok: { provider: "anthropic", model: "", defaultModel: "claude-haiku-4-5", baseUrl: "", hasKey: false, keyHint: null },
          localAI: { preset: "ollama", endpointUrl: "http://127.0.0.1:11434/v1", model: "llama3.2", hasKey: false, keyHint: null, reachable: false, detectedModels: [] },
          cli: { preferred: "auto", detected: [] }
        };
      case "vault.info":
        return {
          workspacePath: "C:\\Users\\User\\AppData\\Local\\Resonant",
          dictationCount: 18,
          meetingCount: 4,
          memoCount: 6,
          historyRetentionDays: 90,
          mcpEnabled: true,
          mcpActive: true
        };
      case "insights.snapshot":
        return {
          range: "allTime",
          totalDictations: 18,
          totalDictationWords: 3820,
          totalDictationSeconds: 1420,
          totalMemos: 6,
          totalMemoWords: 910,
          totalMemoSeconds: 410,
          totalTalkingSeconds: 7450,
          totalCapturedWords: 12480,
          totalMeetings: 4,
          totalMeetingWords: 7750,
          totalMeetingSeconds: 5620,
          averageWordsPerMinute: 158,
          estimatedMinutesSaved: 68.5,
          streakDays: 6,
          longestStreakDays: 14,
          currentLevelName: "Resonant IV",
          currentLevelNumber: 4,
          levelProgress: 0.64,
          wordsToNextLevel: 2520,
          nextLevelName: "Resonant V",
          topApps: [{ id: "win.code.exe", appName: "VS Code", bundleId: "win.code.exe", dictationCount: 10, wordCount: 2100, durationSeconds: 780, shareOfSpeakingTime: 0.55 }],
          meetingApps: [{ id: "Microsoft Teams", appName: "Microsoft Teams", meetingCount: 3, durationSeconds: 4200 }],
          dailyActivity: [
            { day: "2026-11-26", label: "Thu", speakingSeconds: 600, words: 1200, dictations: 4, meetings: 1 },
            { day: "2026-11-27", label: "Fri", speakingSeconds: 950, words: 1940, dictations: 6, meetings: 1 },
            { day: "2026-11-28", label: "Sat", speakingSeconds: 320, words: 680, dictations: 2, meetings: 0 },
            { day: "2026-11-29", label: "Sun", speakingSeconds: 410, words: 890, dictations: 3, meetings: 0 },
            { day: "2026-11-30", label: "Mon", speakingSeconds: 1180, words: 2450, dictations: 5, meetings: 1 },
            { day: "2026-12-01", label: "Tue", speakingSeconds: 840, words: 1820, dictations: 4, meetings: 1 }
          ]
        };
      case "onboarding.state":
        return {
          step: "welcome",
          stepIndex: 0,
          totalSteps: 5,
          triggerKey: "rightOption",
          triggerKeyLabel: "Right Alt",
          triggerShortName: "Right Alt",
          hotkeyMode: "hold",
          triggerOptions: [
            { id: "rightOption", label: "Right Alt", recommended: true },
            { id: "rightControl", label: "Right Ctrl", recommended: false },
            { id: "controlOption", label: "Ctrl + Alt", recommended: false }
          ],
          fnFallbackReason: null,
          selectedMic: "automatic",
          availableMics: settings.availableMics,
          permissions: {
            microphone: true,
            microphoneNotDetermined: false,
            accessibility: true,
            accessibilityPromptFired: false,
            inputMonitoring: true,
            inputMonitoringPromptFired: false,
            allGranted: true
          },
          model: { id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet TDT v3", ready: true, isDownloading: false, progress: 1, statusText: "Ready", error: null },
          isRecording: false,
          isFinishingCapture: false,
          practiceOutcome: null,
          practicePreview: null,
          deliveredAppName: null,
          failedAttempts: 0,
          lastFailureWasMicrophoneStart: false,
          skipReason: null,
          canContinuePractice: true,
          showsMicrophonePicker: true,
          detectedAgentClients: ["VS Code", "Claude Code"],
          agentAccessEnabled: true
        };
      case "auth.providers":
        return [
          { id: "google", title: "Google" },
          { id: "github", title: "GitHub" }
        ];
      case "auth.state":
        return { signedIn: false };
      case "dictionary.list":
        return [{ id: "d1", spoken: "resonent", written: "Resonant", autoLearned: true }];
      case "smartLinks.list":
        return [{ id: "sl1", trigger: "calendar link", url: "https://cal.com/alex", label: "Cal.com", isEnabled: true }];
      case "personalization.status":
        return {
          disclosureLocalMemory: "Stored only on this PC.",
          disclosureCloudExamples: "Never uploaded unless you opt in.",
          disclosureDeviceConsent: "Device-local setting.",
          disclosureHipaaDisabled: "Disabled in HIPAA mode.",
          debugDiagnosticsAvailable: false,
          hipaaMode: false,
          cloudExamplesEnabled: false,
          effectiveCloudExamplesEnabled: false,
          eligibleTermsCount: 4,
          eligibleHabitsCount: 2,
          eligibleFormattingCount: 1,
          correctionEventsCount: 12,
          outcomeStatusText: "Healthy",
          outcomesCoverageText: "92%",
          outcomesNoEditText: "88%",
          entities: [],
          formatPreferences: [],
          styles: []
        };
      case "privacy.excludedApps":
        return {
          excluded: [{ bundleId: "win.1password.exe", name: "1Password" }],
          runningApps: [{ bundleId: "win.code.exe", name: "VS Code" }]
        };
      case "voice.status":
        return {
          hasVoiceProfile: false,
          isRecording: false,
          isSaving: false,
          level: 0,
          elapsed: 0,
          progress: 0,
          canStopAndSave: false,
          minimumDuration: 10,
          errorMessage: null,
          voiceprintCount: 0,
          isVaultCorrupt: false,
          learningEnabled: false,
          saveAudioEnabled: true,
          speakerModelReady: true,
          selectedInputDeviceAvailable: true
        };
      case "meeting.templates":
        return settings.templates.map((t) => ({ id: t.id, name: t.name, summary: "Built-in template", iconName: "doc.text.fill", isBuiltIn: true, sections: [] }));
      case "meeting.webhooks":
        return [];
      case "meetings.recipes":
        return [
          { id: "what_did_i_miss", title: "What did I miss?" },
          { id: "summarize_key_decisions", title: "Summarize key decisions" }
        ];
      case "calendar.state":
        return { status: "authorized", accounts: [{ title: "Local ICS Calendars", kind: "local", calendars: 1 }], eventsToday: 1 };
      case "appleNotes.status":
        return { available: false, enabled: false, folderName: "", accountName: "", includeTranscript: false, accounts: [], folders: [] };
      case "update.status":
      case "app.updateState":
        return { available: false, version: "1.0.0", displayVersion: "1.0.0", phase: null, title: null, subtitle: null, canRelaunch: false };
      case "account.summary":
        return { signedIn: false, email: null, name: null, avatarUrl: null, plan: "Free", wordsUsed: 12480, wordsLimit: null };
      case "icons.native":
        return {};
      default:
        return { ok: true };
    }
  };

  window.webkit = {
    messageHandlers: {
      resonant: {
        postMessage(msg) {
          return Promise.resolve(handleRpc(msg.method, msg.params || {}));
        }
      }
    }
  };
}

const launchOpts = { headless: true };
if (process.env.PLAYWRIGHT_EXECUTABLE_PATH && fs.existsSync(process.env.PLAYWRIGHT_EXECUTABLE_PATH)) {
  launchOpts.executablePath = process.env.PLAYWRIGHT_EXECUTABLE_PATH;
}
const browser = await chromium.launch(launchOpts);
const errors = [];

try {
  const context = await browser.newContext({ viewport: { width: 1200, height: 800 } });
  const page = await context.newPage();
  await page.addInitScript(windowsBridgeInitScript);
  page.on("console", (msg) => {
    if (msg.type() === "error") errors.push(`console.error: ${msg.text()}`);
  });
  page.on("pageerror", (err) => errors.push(`pageerror: ${err.message}`));

  await page.goto(`${baseUrl}/?theme=dark`, { waitUntil: "networkidle" });
  await page.waitForTimeout(400);

  const captionButtons = await page.locator("button[aria-label='Minimize'], button[aria-label='Maximize'], button[aria-label='Close']").count();
  if (captionButtons < 3) {
    throw new Error(`Expected 3 Windows caption buttons, found ${captionButtons}`);
  }
  const fakeLights = await page.locator(".fake-lights").count();
  if (fakeLights > 0) {
    throw new Error(`Expected 0 .fake-lights on Windows, found ${fakeLights}`);
  }

  await page.locator("button[aria-label='Maximize']").first().click();
  const chromeCalls = await page.evaluate(() => window.__winChromeCalls);
  if (!chromeCalls.includes("maximize")) {
    throw new Error("Maximize button did not call __resonantWinChrome('maximize')");
  }
  await page.evaluate(() => document.documentElement.classList.remove("win-maximized"));
  await page.mouse.move(10, 400);
  await page.waitForTimeout(100);

  const bodyText = await page.evaluate(() => document.body.innerText);
  if (/[✨★✦⭐]/.test(bodyText)) {
    throw new Error("Found forbidden sparkle/star character in rendered DOM");
  }
  if (/Reveal in Finder/i.test(bodyText)) {
    throw new Error("Found Mac wording 'Reveal in Finder' on Windows");
  }

  await page.screenshot({ path: path.join(outDir, "webui_01_feed_dark.png") });

  await page.keyboard.press("Control+k");
  await page.waitForTimeout(250);
  await page.screenshot({ path: path.join(outDir, "webui_02_cmdk_dark.png") });
  await page.keyboard.press("Escape");
  await page.waitForTimeout(150);

  await page.keyboard.press("Control+\\");
  await page.waitForTimeout(200);
  await page.screenshot({ path: path.join(outDir, "webui_03_sidebar_collapsed.png") });
  await page.keyboard.press("Control+\\");
  await page.waitForTimeout(200);

  await page.goto(`${baseUrl}/?theme=light`, { waitUntil: "networkidle" });
  await page.waitForTimeout(350);
  await page.screenshot({ path: path.join(outDir, "webui_04_feed_light.png") });

  await page.goto(`${baseUrl}/?theme=dark`, { waitUntil: "networkidle" });
  await page.waitForTimeout(250);
  await page.evaluate(() => window.__resonantPush?.("nav.open", { screen: "settings", section: "general" }));
  await page.waitForTimeout(350);
  await page.screenshot({ path: path.join(outDir, "webui_05_settings_general.png") });

  const settingsText = await page.evaluate(() => document.body.innerText);
  if (/Apple Intelligence|Apple Notes/i.test(settingsText)) {
    throw new Error("Found macOS-only Apple Intelligence or Apple Notes in Windows Settings");
  }

  await page.evaluate(() => window.__resonantPush?.("nav.open", { screen: "settings", section: "speech-models" }));
  await page.waitForTimeout(350);
  await page.screenshot({ path: path.join(outDir, "webui_06_settings_models.png") });

  await page.evaluate(() => window.__resonantPush?.("nav.open", { screen: "settings", section: "ai" }));
  await page.waitForTimeout(350);
  const aiText = await page.evaluate(() => document.body.innerText);
  if (/Apple Intelligence/i.test(aiText)) {
    throw new Error("Found Apple Intelligence row in Windows AI settings");
  }
  await page.screenshot({ path: path.join(outDir, "webui_07_settings_ai.png") });

  await page.evaluate(() => window.__resonantPush?.("nav.open", { screen: "insights" }));
  await page.waitForTimeout(350);
  await page.screenshot({ path: path.join(outDir, "webui_08_insights.png") });

  // Writing style rules: Windows wording, and text fields that keep an edge in high contrast.
  await page.evaluate(() => window.__resonantPush?.("nav.open", { screen: "settings", section: "dictation" }));
  await page.waitForSelector("#sec-advanced");
  await page.evaluate(() => { document.querySelector("#sec-advanced").open = true; });
  await page.locator(".wsr-toggle").first().click();
  const rulesText = await page.locator("#sec-advanced").innerText();
  await page.locator("#wsr-add").click();
  const matchField = page.locator(".wsr-form input").first();
  const macWords = `${rulesText} ${await matchField.getAttribute("placeholder")}`.match(/bundle ID|iMessage|menu bar|\bMac\b|⌘/gi);
  if (macWords) throw new Error(`Found Mac wording in Windows writing style rules: ${macWords.join(", ")}`);
  if ((await page.locator(".wsr-toggle[aria-expanded='true']").count()) !== 1) {
    throw new Error("Writing style rules: expected one open rule");
  }
  await page.setViewportSize({ width: 1200, height: 1400 });
  const rulesSection = page.locator("#personalization");
  await rulesSection.screenshot({ path: path.join(outDir, "webui_16_writing_style_rules.png") });
  await page.emulateMedia({ forcedColors: "active" });
  const fieldEdge = await matchField.evaluate((el) => getComputedStyle(el).borderTopWidth);
  if (fieldEdge !== "1px") throw new Error(`Writing style rules: text field has no edge in high contrast (${fieldEdge})`);
  await rulesSection.screenshot({ path: path.join(outDir, "webui_17_writing_style_rules_hc.png") });
  await page.emulateMedia({ forcedColors: "none" });
  await page.setViewportSize({ width: 1200, height: 800 });

  const compPage = await context.newPage();
  await compPage.setViewportSize({ width: 392, height: 620 });
  await compPage.addInitScript(windowsBridgeInitScript);
  await compPage.goto(`${baseUrl}/?view=companion&theme=dark`, { waitUntil: "networkidle" });
  await compPage.waitForTimeout(250);
  await compPage.evaluate(() => window.__resonantPush?.("companion.mode", { mode: "panel" }));
  await compPage.waitForTimeout(350);
  await compPage.screenshot({ path: path.join(outDir, "webui_09_companion.png") });
  await compPage.close();

  const onbPage = await context.newPage();
  await onbPage.setViewportSize({ width: 640, height: 640 });
  await onbPage.addInitScript(windowsBridgeInitScript);
  await onbPage.goto(`${baseUrl}/?view=onboarding&theme=dark`, { waitUntil: "networkidle" });
  await onbPage.waitForTimeout(350);
  await onbPage.screenshot({ path: path.join(outDir, "webui_10_onboarding.png") });
  await onbPage.close();

  const authPage = await context.newPage();
  await authPage.setViewportSize({ width: 440, height: 600 });
  await authPage.addInitScript(windowsBridgeInitScript);
  await authPage.goto(`${baseUrl}/?view=auth&theme=dark`, { waitUntil: "networkidle" });
  await authPage.waitForTimeout(350);
  await authPage.screenshot({ path: path.join(outDir, "webui_11_auth.png") });
  await authPage.close();

  const indPage = await context.newPage();
  await indPage.setViewportSize({ width: 480, height: 180 });
  await indPage.goto(`${baseUrl}/indicator.html`, { waitUntil: "networkidle" });
  await indPage.evaluate(() => {
    window.__resonantIndicatorUpdate?.({
      kind: "dictation",
      style: "bottomPill",
      state: "recording",
      level: 0.72,
      hue: 0.6,
      bottomPillLayout: "glass",
      previewText: "The invoice is $250 for 21 seats"
    });
  });
  await indPage.waitForTimeout(250);
  await indPage.screenshot({ path: path.join(outDir, "webui_12_indicator_pill.png"), omitBackground: false });

  // The Glass Pill's menus come out on hover, and choosing a microphone reaches the app.
  await indPage.evaluate(() => {
    window.__sent = [];
    window.chrome = { ...window.chrome, webview: { postMessage: (m) => window.__sent.push(JSON.parse(m)) } };
    window.__resonantIndicatorUpdate?.({
      kind: "dictation", style: "bottomPill", state: "recording", level: 0.6, bottomPillLayout: "glass", modelMaker: "nvidia",
      micSelection: "a", availableMics: [{ id: "a", name: "Shure MV7" }, { id: "b", name: "Realtek Microphone Array" }],
    });
  });
  await indPage.waitForTimeout(400);
  await indPage.hover("#gp-slot");
  await indPage.waitForTimeout(600);
  await indPage.click('[data-gp-mic="b"]');
  const picked = await indPage.evaluate(() => window.__sent.find((m) => m.indicatorAction === "mic.select")?.micId);
  if (picked !== "b") throw new Error(`Glass Pill mic menu: expected mic.select for "b", got ${picked}`);
  await indPage.evaluate(() => { for (const b of document.querySelectorAll("[data-gp-mic]")) b.click(); });
  const gp = {
    send: (over) => indPage.evaluate((o) => window.__resonantIndicatorUpdate?.({
      kind: "dictation", style: "bottomPill", state: "recording", mode: "dictation", level: 0.5, bottomPillLayout: "glass", modelMaker: "nvidia",
      micName: "Shure MV7", micSelection: "a", availableMics: [{ id: "a", name: "Shure MV7" }, { id: "b", name: "Realtek Microphone Array" }], ...o,
    }), over ?? {}),
    sent: (key) => indPage.evaluate((k) => window.__sent.filter((m) => k in m).map((m) => m[k]), key),
    expect: (what, got, want) => {
      if (JSON.stringify(got) !== JSON.stringify(want)) throw new Error(`Glass Pill ${what}: expected ${JSON.stringify(want)}, got ${JSON.stringify(got)}`);
    },
  };
  gp.expect("closing menu takes no second click", (await gp.sent("indicatorAction")).filter((a) => a === "mic.select").length, 1);

  // The app hears when a menu opens, so Esc can close it and leave the recording alone.
  gp.expect("menu open/closed messages", await gp.sent("indicatorMenuOpen"), [true, false]);
  await indPage.mouse.move(5, 5);
  await gp.send({ micSelection: "b", micPending: true });
  await indPage.waitForTimeout(400);
  await indPage.hover("#gp-slot");
  await indPage.waitForTimeout(600);
  gp.expect("pending microphone note", await indPage.textContent(".gp-note"), "Switches when you next start talking");
  await indPage.evaluate(() => window.__resonantIndicatorCloseMenu());
  await indPage.mouse.move(...(await indPage.locator("#gp-slot").boundingBox().then((b) => [b.x + 6, b.y + 6])));
  await indPage.waitForTimeout(500);
  gp.expect("menu stays shut under a resting pointer", await indPage.isHidden("#gp-menu"), true);
  gp.expect("menu messages after Esc", (await gp.sent("indicatorMenuOpen")).at(-1), false);

  // A model that isn't downloaded can be picked, and says what it costs first.
  await indPage.hover("#gp-disc");
  await indPage.evaluate(() => window.__resonantIndicatorModels([
    { id: "x", name: "Parakeet v3", maker: "nvidia", isActive: true, isDownloaded: true },
    { id: "y", name: "Cohere Transcribe 2", maker: "cohere", isDownloaded: false, sizeLabel: "1.9 GB" },
  ]));
  await indPage.waitForTimeout(600);
  const modelDetail = () => indPage.locator(".gp-opt").nth(1).locator(".d").allTextContents();
  gp.expect("undownloaded model row", await modelDetail(), ["↓ 1.9 GB"]);
  // Deleting a model in Settings reaches a menu that is already showing it.
  const modelRows = (isDownloaded) => indPage.evaluate((isDownloaded) => window.__resonantIndicatorModels([
    { id: "x", name: "Parakeet v3", maker: "nvidia", isActive: true, isDownloaded: true },
    { id: "y", name: "Cohere Transcribe 2", maker: "cohere", isDownloaded, sizeLabel: "1.9 GB" },
  ]), isDownloaded);
  for (const isDownloaded of [true, false]) {
    await modelRows(isDownloaded);
    await indPage.waitForTimeout(200);
    gp.expect(`model row, downloaded: ${isDownloaded}`, await modelDetail(), isDownloaded ? [] : ["↓ 1.9 GB"]);
  }

  // A running agent can be stopped from the pill.
  await indPage.mouse.move(5, 5);
  await gp.send({ state: "transcribing", mode: "command" });
  gp.expect("no cancel before the agent starts", await indPage.isHidden("#gp-slot"), true);
  await gp.send({ state: "processing", mode: "command", commandAgentName: "Claude", commandStepNote: "Reading files" });
  await indPage.waitForTimeout(400);
  await indPage.click("#gp-slot");
  gp.expect("cancel command", (await gp.sent("indicatorAction")).at(-1), "command.cancel");

  // A problem reports that it is being used, then that it is not.
  await indPage.mouse.move(5, 5);
  await gp.send({ state: "error", errorMessage: "No input device found", errorActionLabel: "Choose microphone", errorActionKind: "openAudioSettings" });
  await indPage.waitForTimeout(700);
  await indPage.hover(".gp-fix");
  await indPage.mouse.move(5, 5);
  await indPage.waitForTimeout(100);
  gp.expect("problem in-use messages", await gp.sent("indicatorInUse"), [true, false]);

  await indPage.evaluate(() => {
    window.__resonantIndicatorUpdate?.({
      kind: "dictation",
      style: "glassOrb",
      state: "recording",
      level: 0.8,
      glassOrbSize: "large",
      glassOrbTint: "indigo",
      glassOrbOpacity: 0.95
    });
  });
  await indPage.waitForTimeout(250);
  await indPage.screenshot({ path: path.join(outDir, "webui_13_indicator_orb.png"), omitBackground: false });

  // Idle model download / loading rows. These render without a desktop session,
  // unlike `resonant.exe --e2e-visual-tour`, so the nightly always gets them.
  const transferStates = [
    {
      file: "webui_14_indicator_model_download.png",
      transfer: { modelName: "Parakeet TDT 0.6B v3", statusText: "Downloading Parakeet TDT 0.6B v3…", detailText: "Preparing files…", progress: 0.62, isLoading: false },
    },
    {
      file: "webui_15_indicator_model_loading.png",
      transfer: { modelName: "Parakeet TDT 0.6B v3", statusText: "Loading Parakeet TDT 0.6B v3…", isLoading: true },
    },
  ];
  for (const { file, transfer } of transferStates) {
    await indPage.evaluate((modelTransfer) => {
      window.__resonantIndicatorUpdate?.({
        kind: "dictation",
        style: "bottomPill",
        state: "idle",
        level: 0,
        bottomPillLayout: "glass",
        modelTransfer,
      });
    }, transfer);
    await indPage.waitForTimeout(250);
    const bar = await indPage.locator("[role='progressbar']:visible").count();
    if (bar < 1) {
      throw new Error(`${file}: expected a visible role=progressbar for the model transfer row`);
    }
    await indPage.screenshot({ path: path.join(outDir, file), omitBackground: false });
  }
  await indPage.close();

  // Something Resonant learned: the Glass Pill's drop, and the card every other style uses.
  const learnPage = await context.newPage();
  learnPage.on("pageerror", (err) => errors.push(`pageerror: ${err.message}`));
  await learnPage.setViewportSize({ width: 520, height: 220 });
  await learnPage.goto(`${baseUrl}/indicator.html`, { waitUntil: "networkidle" });
  await learnPage.evaluate(() => {
    window.__sent = [];
    window.chrome = { ...window.chrome, webview: { postMessage: (m) => window.__sent.push(JSON.parse(m)) } };
  });
  const learnExpect = (what, got, want) => {
    if (JSON.stringify(got) !== JSON.stringify(want)) throw new Error(`Learned, ${what}: expected ${JSON.stringify(want)}, got ${JSON.stringify(got)}`);
  };
  const shortEdit = { wordLearnKind: "editLearned", spoken: "I will send it", written: "I’ll send it", wordLearnAppName: "Slack", wordLearnId: "short" };
  const longEdit = { wordLearnKind: "editLearned", spoken: "I will send the deck over tomorrow", written: "I’ll send the deck over tomorrow morning", wordLearnAppName: "Microsoft Teams", wordLearnId: "long" };
  const confirm = { wordLearnKind: "confirm", spoken: "resonance", written: "Resonant", count: 3 };
  const learnShot = (file) => learnPage.screenshot({ path: path.join(outDir, file) });
  const learn = async (style, state) => {
    await learnPage.mouse.move(2, 2);
    await learnPage.evaluate((s) => window.__resonantIndicatorUpdate?.({ kind: "wordLearn", bottomPillLayout: "glass", wordLearnDurationMs: 60000, ...s }), { style, ...state });
    if (style === "bottomPill") {
      await learnPage.waitForFunction((w) => document.querySelector("#gp-menu .gp-learn:not(.heard) .w")?.textContent === w, state.written);
    }
    await learnPage.waitForTimeout(500);
  };
  const dropHeight = () => learnPage.evaluate(() => Math.round(document.getElementById("gp-menu").getBoundingClientRect().height));

  await learn("bottomPill", shortEdit);
  learnExpect("short edit drop height", await dropHeight(), 55);
  learnExpect("short edit label", await learnPage.textContent(".gp-learn .k"), "Learned edit");
  await learnShot("webui_18_learned_edit_glass.png");
  await learn("bottomPill", longEdit);
  learnExpect("long edit drop height", await dropHeight(), 76);
  await learnShot("webui_19_learned_edit_tall_glass.png");
  await learnPage.click(".gp-learn [data-action='wordLearn.undoEdit']");
  learnExpect("Undo message", await learnPage.evaluate(() => window.__sent.filter((m) => m.indicatorAction === "wordLearn.undoEdit").map((m) => m.eventId)), ["long"]);
  await learn("bottomPill", confirm);
  learnExpect("confirm buttons", await learnPage.locator(".gp-learn button").allTextContents(), ["Keep", "Skip"]);
  await learnPage.keyboard.press("Tab");
  // A ring in the tile's own color has to sit outside it to be seen.
  learnExpect("Keep focus ring", await learnPage.evaluate(() => [document.activeElement.textContent, parseFloat(getComputedStyle(document.activeElement).outlineOffset) > 0]), ["Keep", true]);
  await learnShot("webui_20_learned_confirm_glass.png");
  await learnPage.evaluate(() => document.activeElement.blur());

  await learn("notch", shortEdit);
  learnExpect("card weight", await learnPage.evaluate(() => getComputedStyle(document.querySelector("#learn .written")).fontWeight), "600");
  await learnShot("webui_21_learned_edit_card.png");
  await learn("notch", longEdit);
  await learnShot("webui_22_learned_edit_tall_card.png");
  // Reaching for a button must not move another one under the pointer.
  await learn("notch", confirm);
  for (const [id, label] of [["#learn-dismiss", "Skip"], ["#learn-save", "Keep"]]) {
    await learnPage.mouse.move(2, 2);
    await learnPage.waitForTimeout(300);
    const box = await learnPage.locator(id).boundingBox();
    const at = [box.x + box.width / 2, box.y + box.height / 2];
    await learnPage.mouse.move(...at);
    await learnPage.waitForTimeout(300);
    learnExpect(`button under the pointer aimed at ${label}`, await learnPage.evaluate(([x, y]) => document.elementFromPoint(x, y)?.closest("button")?.textContent, at), label);
  }
  await learnShot("webui_23_learned_confirm_card.png");

  // High contrast: the button under the pointer is Highlight, readable, and not the same as the filled Keep.
  await learnPage.emulateMedia({ forcedColors: "active" });
  for (const [style, keep, skip] of [["bottomPill", ".gp-act.yes", ".gp-act:not(.yes)"], ["notch", "#learn-save", "#learn-dismiss"]]) {
    await learn(style, confirm);
    await learnPage.hover(skip);
    await learnPage.waitForTimeout(250);
    const seen = await learnPage.evaluate(([keepSel, skipSel]) => {
      const probe = document.createElement("i");
      probe.style.cssText = "forced-color-adjust:none;background:Highlight;color:HighlightText";
      document.body.append(probe);
      const look = (el) => { const c = getComputedStyle(el); return [c.backgroundColor, c.color]; };
      const out = { keep: look(document.querySelector(keepSel)), skip: look(document.querySelector(skipSel)), highlight: look(probe) };
      probe.remove();
      return out;
    }, [keep, skip]);
    learnExpect(`high contrast ${style}, hovered Skip`, seen.skip, seen.highlight);
    if (seen.keep[0] === seen.skip[0]) throw new Error(`Learned, high contrast ${style}: Keep and hovered Skip share a fill (${seen.keep[0]})`);
  }
  await learnPage.keyboard.press("Tab");
  const ring = await learnPage.evaluate(() => {
    const probe = document.createElement("i");
    probe.style.color = "CanvasText";
    document.body.append(probe);
    const out = [document.activeElement.id, getComputedStyle(document.activeElement).outlineColor === getComputedStyle(probe).color];
    probe.remove();
    return out;
  });
  learnExpect("high contrast card, Keep focus ring in CanvasText", ring, ["learn-save", true]);
  await learnShot("webui_24_learned_confirm_card_hc.png");
  await learnPage.close();

  if (errors.length > 0) {
    throw new Error(`Browser errors detected:\n${errors.join("\n")}`);
  }

  console.log(`E2E WebUI Playwright checks PASSED. Screenshots written to ${outDir}`);
} finally {
  await browser.close();
  server.close();
}
