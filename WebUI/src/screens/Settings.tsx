import { useCallback, useEffect, useRef, useState } from "react";
import { Switch } from "@base-ui/react/switch";
import {
  call,
  onPush,
  type AppleNotesStatus,
  type AppUpdateState,
  type AskRecipe,
  type CalendarState,
  type FullSettings,
  type LocalSyncStatus,
  type MeetingTemplateDTO,
  type MeetingTemplateSectionDTO,
  type PasteDiagnosticReport,
  type VoiceProfileStatus,
  type WebhookDeliveryDTO,
} from "../bridge";
import { AIStatusPill } from "../components/AIStatusPill";
import { AskTemplatesManager } from "../components/AskTemplatesManager";
import { Icons } from "../components/Icons";
import { GlyphTile } from "../components/AppLogo";
import { BRANDS } from "../brands";
import { siGooglecalendar, siIcloud } from "simple-icons";
import { ensureSpeakerModels, MeetingModelsCards } from "./SettingsModels";
import { WritingScreen } from "./Writing";
import { VocabularyScreen } from "./Vocabulary";
import { announceSettingsChanged, displayKeyLabel, hotkeyInfo } from "../hotkeys";
import { byPlatform, deviceName, isWindowsPlatform, localizeCopy, modShortcut, revealLabel, thisDevice } from "../platform";
import { chordName, currentPlatform, fitsCorner, KeyboardCorner, Keys, keySpec } from "../components/Keys";
import { PrivacyScreen } from "./Privacy";
import { dictationIndicatorOptions, resolvedIndicatorStyle } from "./DictationIndicatorPicker";
import { meetingIndicatorOptions, resolvedMeetingIndicatorStyle } from "./MeetingIndicatorPicker";
import "../screens.css";

export {
  DICTATION_INDICATOR_OPTIONS,
  dictationIndicatorOptions,
  resolvedIndicatorStyle,
  type DictationIndicatorOption,
} from "./DictationIndicatorPicker";

export type SettingsPage =
  | "general"
  | "dictation"
  | "speech-models"
  | "memos"
  | "writing"
  | "meetings"
  | "indicators"
  | "commands"
  | "privacy"
  | "ai"
  | "vocabulary"
  | "mcp"
  | "account"
  | "diagnostics";

/** Dictation's sub-tabs. Writing and Vocabulary keep their own routes (deep links), shown as tabs. */
export type DictationTab = "general" | "writing" | "vocabulary";
export const dictationTabFor = (page: SettingsPage): DictationTab | null =>
  page === "dictation" ? "general" : page === "writing" ? "writing" : page === "vocabulary" ? "vocabulary" : null;

/** Pages reached through another page's tab (or merged into it) have no sidebar row of their own. */
export function sidebarPageFor(page: SettingsPage): SettingsPage {
  if (page === "writing" || page === "vocabulary") return "dictation";
  if (page === "diagnostics") return "account";
  return page;
}

const LANGUAGES: { code: string; label: string }[] = [
  { code: "auto", label: "Auto-detect" },
  { code: "en", label: "English" },
  { code: "de", label: "German" },
  { code: "fr", label: "French" },
  { code: "es", label: "Spanish" },
  { code: "it", label: "Italian" },
  { code: "pt", label: "Portuguese" },
  { code: "nl", label: "Dutch" },
  { code: "sv", label: "Swedish" },
  { code: "da", label: "Danish" },
  { code: "fi", label: "Finnish" },
  { code: "pl", label: "Polish" },
  { code: "cs", label: "Czech" },
  { code: "el", label: "Greek" },
  { code: "hu", label: "Hungarian" },
  { code: "ro", label: "Romanian" },
  { code: "tr", label: "Turkish" },
  { code: "ru", label: "Russian" },
  { code: "ar", label: "Arabic" },
  { code: "hi", label: "Hindi" },
  { code: "ja", label: "Japanese" },
  { code: "ko", label: "Korean" },
  { code: "zh", label: "Chinese" },
  { code: "yue", label: "Cantonese" },
  { code: "th", label: "Thai" },
  { code: "vi", label: "Vietnamese" },
  { code: "id", label: "Indonesian" },
  { code: "ms", label: "Malay" },
  { code: "fil", label: "Filipino" },
  { code: "fa", label: "Persian" },
  { code: "mk", label: "Macedonian" },
];

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

/** Every Settings page, in the order the sidebar lists them. The sidebar
 *  (App.tsx) owns navigation; AI & Processing, Vocabulary and AI apps render their own screens. */
export const SETTINGS_PAGES: { id: SettingsPage; label: string; title: string; sub?: string; icon: () => React.ReactNode; hidden?: boolean }[] = [
  { id: "general", label: "General", title: "General", get sub() { return byPlatform("Updates, appearance, notch overlay, and feedback sounds.", "Updates, appearance, top overlay, and feedback sounds."); }, icon: () => <Icons.gear /> },
  { id: "dictation", label: "Dictation", title: "Dictation", sub: "Trigger key, delivery, microphones, writing style and vocabulary.", icon: () => <Icons.dictation /> },
  { id: "speech-models", label: "Speech Models", title: "Speech Models", icon: () => <Icons.speech /> },
  { id: "memos", label: "Memos", title: "Memos", sub: "Quick voice notes from any app.", icon: () => <Icons.memo /> },
  { id: "meetings", label: "Meetings", title: "Meetings", sub: "Calendar, detection, transcription, voice ID, webhooks and notes.", icon: () => <Icons.meeting /> },
  { id: "indicators", label: "Indicators", title: "Indicators", icon: () => <Icons.indicator /> },
  { id: "commands", label: "Commands", title: "Commands", icon: () => <Icons.command /> },
  { id: "ai", label: "AI & Processing", title: "AI & Processing", icon: () => <Icons.cpu /> },
  { id: "mcp", label: "AI apps (MCP)", title: "AI apps", icon: () => <Icons.mcpLogo /> },
  { id: "privacy", label: "Privacy", title: "Privacy", icon: () => <Icons.shield /> },
  { id: "account", label: "Support", title: "Support", sub: "Get help, join the community, check your mic, and back up locally.", icon: () => <Icons.support /> },
  // Reached through Dictation's tabs and Support; kept so deep links still land.
  { id: "writing", label: "Writing", title: "Dictation", icon: () => <Icons.pen />, hidden: true },
  { id: "vocabulary", label: "Vocabulary", title: "Dictation", icon: () => <Icons.words />, hidden: true },
  { id: "diagnostics", label: "Diagnostics", title: "Support", icon: () => <Icons.pulse />, hidden: true },
];

export const isSettingsPage = (v: string | null): v is SettingsPage => SETTINGS_PAGES.some((p) => p.id === v);

/** True while the Commands Settings page is hidden until voice commands are ready. */
export const COMMANDS_HIDDEN = SETTINGS_PAGES.some((p) => p.id === "commands" && Boolean(p.hidden));

export interface ShortcutRowSpec {
  id: string;
  label: string;
  prefix?: string;
  keys: string[];
}

/** Shortcuts listed under Settings › Dictation › Shortcuts. Omits Voice Command while Commands is hidden, and omits Memo rows when Control is a primary or alternate trigger. */
export function dictationShortcutRows(
  s: Pick<FullSettings, "hotkeyTrigger" | "hotkeyTriggerLabel" | "hotkeyMode" | "hotkeyHoldLockEnabled" | "hotkeyDoubleTapLockEnabled" | "aiCommandsEnabled" | "commandShortcutEnabled" | "hotkeyShortcutsLegend" | "hotkeyAlternateTriggers"> | null,
  { commandsHidden = COMMANDS_HIDDEN }: { commandsHidden?: boolean } = {},
): ShortcutRowSpec[] {
  const triggerLabel = s?.hotkeyTriggerLabel?.trim() || "fn";
  const isHoldMode = (s?.hotkeyMode ?? "hold") === "hold";
  const triggerKeyName = s?.hotkeyTrigger === "fn" ? "fn" : triggerLabel;
  const { memoAvailable } = hotkeyInfo(s);
  return [
    ...(isHoldMode
      ? [
          { id: "dictate", label: "Dictate", prefix: "Hold", keys: [triggerKeyName] },
          ...(s?.hotkeyHoldLockEnabled !== false
            ? [{ id: "lock-space", label: "Hands-free", keys: [triggerKeyName, "Space"] }]
            : []),
          ...(s?.hotkeyDoubleTapLockEnabled === true
            ? [{ id: "lock-double-tap", label: "Hands-free", prefix: "Double-tap", keys: [triggerKeyName] }]
            : []),
        ]
      : [{ id: "dictate", label: "Dictate (hands-free)", prefix: "Tap", keys: [triggerKeyName] }]),
    ...(memoAvailable
      ? [
          { id: "memo", label: "Memo", keys: [triggerKeyName, "⌃ Control"] },
          ...(s?.hotkeyHoldLockEnabled !== false
            ? [{ id: "memo-lock", label: "Hands-free memo", keys: [triggerKeyName, "⌃ Control", "Space"] }]
            : []),
        ]
      : []),
    ...(!commandsHidden && s?.aiCommandsEnabled !== false && (s?.commandShortcutEnabled === true || s?.aiCommandsEnabled === true)
      ? [{ id: "command", label: "Voice command", keys: s?.hotkeyShortcutsLegend?.find((r) => r.id === "command")?.keys ?? [triggerKeyName, "⇧ Shift"] }]
      : []),
  ];
}

/** True when the Spacebar hands-free lock toggle applies (always in Hold mode, or in Toggle mode when Memo is available). */
export function showsSpacebarLockToggle(
  s: Pick<FullSettings, "hotkeyTrigger" | "hotkeyTriggerLabel" | "hotkeyMode" | "hotkeyShortcutsLegend" | "hotkeyAlternateTriggers"> | null,
): boolean {
  const isHoldMode = (s?.hotkeyMode ?? "hold") === "hold";
  return isHoldMode || hotkeyInfo(s).memoAvailable;
}

/** One Settings page as a single centred column. Pages are picked in the sidebar. */
export function SettingsScreen({
  page,
  onBack,
  onOpenImport,
  initialAnchor,
  onClearedWorkspace,
  onNavigate,
}: {
  page: Exclude<SettingsPage, "ai" | "mcp" | "speech-models" | "commands" | "indicators">;
  /** Switch Settings page (Dictation tabs, links to Speech Models). */
  onNavigate?: (page: SettingsPage) => void;
  /** Only when the sidebar is hidden, so there's still a visible way out. */
  onBack?: () => void;
  onOpenImport: () => void;
  initialAnchor?: string | null;
  onClearedWorkspace?: () => void;
}) {
  const [s, setS] = useState<FullSettings | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [diagSent, setDiagSent] = useState(false);
  const [updateState, setUpdateState] = useState<AppUpdateState | null>(null);
  const [checkingUpdate, setCheckingUpdate] = useState(false);
  const [micTesting, setMicTesting] = useState(false);
  const [micTestLevel, setMicTestLevel] = useState<{ level: number; status: string } | null>(null);
  const [pasteTesting, setPasteTesting] = useState(false);
  const [pasteReport, setPasteReport] = useState<PasteDiagnosticReport | null>(null);
  const [hotWordDraft, setHotWordDraft] = useState("");
  const [voice, setVoice] = useState<VoiceProfileStatus | null>(null);
  const [templates, setTemplates] = useState<MeetingTemplateDTO[]>([]);
  const [askRecipes, setAskRecipes] = useState<AskRecipe[]>([]);
  const [templateMgrOpen, setTemplateMgrOpen] = useState(false);
  const [editingTplId, setEditingTplId] = useState<string | null>(null);
  const [tplName, setTplName] = useState("");
  const [tplSummary, setTplSummary] = useState("");
  const [tplPrompt, setTplPrompt] = useState("");
  const [webhooks, setWebhooks] = useState<WebhookDeliveryDTO[]>([]);
  const [webhookUrlDraft, setWebhookUrlDraft] = useState("");
  const [webhookSecretDraft, setWebhookSecretDraft] = useState("");
  /** Which memo chord the keyboard drawing shows; hovering the lock row presses Space too. */
  const [memoChord, setMemoChord] = useState<"memo" | "lock">("memo");
  const [showWebhookSecret, setShowWebhookSecret] = useState(false);
  const diagTimer = useRef<number | null>(null);
  const updateSeq = useRef(0);

  useEffect(() => {
    return () => {
      if (diagTimer.current !== null) window.clearTimeout(diagTimer.current);
    };
  }, []);

  useEffect(() => {
    if (s?.hotWord !== undefined) setHotWordDraft(s.hotWord);
  }, [s?.hotWord]);

  useEffect(() => {
    if (s?.meetingWebhookURL !== undefined) setWebhookUrlDraft(s.meetingWebhookURL);
  }, [s?.meetingWebhookURL]);

  useEffect(() => {
    if (s?.meetingWebhookSecret !== undefined) setWebhookSecretDraft(s.meetingWebhookSecret);
  }, [s?.meetingWebhookSecret]);

  const load = useCallback(() => {
    return call("settings.full")
      .then((res) => {
        setS(res);
        setError(null);
      })
      .catch((e) => setError(errorText(e)));
  }, []);

  useEffect(() => {
    load();
  }, [load]);

  useEffect(() => {
    call("app.updateState").then(setUpdateState).catch(() => undefined);
    return onPush((e) => {
      if (e.name === "update.changed") setUpdateState(e.payload);
      if (e.name === "mic.testLevel") setMicTestLevel(e.payload);
      if (e.name === "voice.enrollState") setVoice(e.payload);
    });
  }, []);

  useEffect(() => {
    if (page !== "meetings") return;
    call("voice.status").then(setVoice).catch(() => undefined);
    call("templates.list").then(setTemplates).catch(() => undefined);
    call("meetings.recipes").then(setAskRecipes).catch(() => undefined);
    call("webhooks.deliveries").then(setWebhooks).catch(() => undefined);
    return onPush((e) => {
      if (e.name === "meeting.changed") {
        call("meetings.recipes").then(setAskRecipes).catch(() => undefined);
      }
    });
  }, [page]);

  useEffect(() => {
    if (page !== "dictation" && page !== "account" && page !== "diagnostics" && micTesting) {
      setMicTesting(false);
      setMicTestLevel(null);
      call("mic.testStop").catch(() => undefined);
    }
  }, [page, micTesting]);

  useEffect(() => {
    return () => {
      call("mic.testStop").catch(() => undefined);
    };
  }, []);

  const update = useCallback(
    async (patch: Partial<Record<string, boolean | number | string | string[] | null>>) => {
      const seq = ++updateSeq.current;
      setError(null);
      // Flip the control now. The reply can arrive late (Open at login waits on
      // macOS), so it never moves a control the user just set back to its old value.
      setS((prev) => (prev ? ({ ...prev, ...patch } as FullSettings) : prev));
      // Speaker learning is built in: fetch its local models quietly when it's turned on.
      if (patch.meetingVoiceprintLearningEnabled === true || patch.meetingRecordingEnabled === true) void ensureSpeakerModels();
      try {
        const next = await call("settings.update", { patch });
        if (seq === updateSeq.current) setS(next);
        announceSettingsChanged();
      } catch (e) {
        if (seq === updateSeq.current) {
          setError(errorText(e));
          load();
        }
      }
    },
    [load],
  );

  useEffect(() => {
    if (!initialAnchor) return;
    const el = document.getElementById(initialAnchor);
    el?.scrollIntoView({ behavior: "smooth", block: "start" });
  }, [initialAnchor, page]);

  const exportDiagnostics = async () => {
    setError(null);
    try {
      await call("app.exportDiagnostics");
      setDiagSent(true);
      if (diagTimer.current !== null) window.clearTimeout(diagTimer.current);
      diagTimer.current = window.setTimeout(() => setDiagSent(false), 2000);
    } catch (e) {
      setError(errorText(e));
    }
  };

  const renderToggle = (key: keyof FullSettings, title: string, desc: string) => (
    <div className="set" key={String(key)}>
      <div>
        <b>{title}</b>
        <small>{desc}</small>
      </div>
      <Switch.Root
        className="sw"
        checked={Boolean(s?.[key])}
        disabled={!s}
        onCheckedChange={(v) => update({ [key]: v })}
        aria-label={title}
      >
        <Switch.Thumb className="sw-th" />
      </Switch.Root>
    </div>
  );

  const triggerLabel = s?.hotkeyTriggerLabel?.trim() || "fn";
  const { memoKeys, memoLockKeys, memoAvailable } = hotkeyInfo(s);
  const memoOnCorner = currentPlatform() === "mac" && fitsCorner(memoLockKeys);
  // "fn and Control" are the two corner keys; any other chord gets its keys named.
  const memoIsCornerPair = memoKeys.length === 2 && memoKeys.map((k) => keySpec(k).id).sort().join() === "control,fn";
  // Older app builds send no options: offer the current key alone so the row still reads.
  const triggerOptions = s?.hotkeyTriggerOptions?.length
    ? s.hotkeyTriggerOptions
    : s ? [{ id: s.hotkeyTrigger, label: triggerLabel }] : [];
  const triggerInOptions = Boolean(s && triggerOptions.some((o) => o.id === s.hotkeyTrigger));
  const isHoldMode = (s?.hotkeyMode ?? "hold") === "hold";
  const triggerKeyName = s?.hotkeyTrigger === "fn" ? "fn" : triggerLabel;
  // The trigger as the user's keyboard prints it, for sentences ("Right Alt" on Windows).
  const triggerKeyText = displayKeyLabel(triggerKeyName);
  const activeIndicatorStyle = resolvedIndicatorStyle(s);
  const dictationShortcuts = dictationShortcutRows(s);
  const selectedMicInList = Boolean(
    s?.inputDeviceUID && s.availableMics.some((m) => m.uid === s.inputDeviceUID),
  );
  const selectedMicName =
    s?.availableMics.find((m) => m.uid === s.inputDeviceUID)?.name ?? "Selected microphone";
  const selectedLangInList = Boolean(
    s?.transcriptionLanguage && LANGUAGES.some((l) => l.code === s.transcriptionLanguage),
  );
  const selectedTemplateInList = Boolean(
    s?.meetingDefaultTemplateID && s.templates.some((t) => t.id === s.meetingDefaultTemplateID),
  );

  if (page === "privacy") {
    return (
      <PrivacyScreen
        s={s}
        onUpdate={update}
        onBack={onBack}
        initialAnchor={initialAnchor}
        onClearedWorkspace={onClearedWorkspace ?? (() => {})}
      />
    );
  }

  const shownPage = sidebarPageFor(page);
  const meta = SETTINGS_PAGES.find((p) => p.id === shownPage)!;
  const dictTab = dictationTabFor(page);
  const supportPage = shownPage === "account";

  const pasteTestRow = (
    <>
    <div className="set">
      <div>
        <b>Test auto-paste</b>
        <small>Checks that Resonant can paste into the app you were just using.</small>
      </div>
      <button
        type="button"
        className="btn s sm"
        disabled={pasteTesting}
        onClick={() => {
          setPasteTesting(true);
          void call("diagnostics.pasteTest", {})
            .then(setPasteReport)
            .catch((e) => setError(errorText(e)))
            .finally(() => setPasteTesting(false));
        }}
      >
        {pasteTesting ? "Testing…" : "Run test"}
      </button>
    </div>
    {pasteReport && <PasteResult report={pasteReport} />}
    </>
  );

  const micTestButton = (
    <button
      type="button"
      className="btn s sm"
      onClick={() => {
        if (micTesting) {
          setMicTesting(false);
          setMicTestLevel(null);
          void call("mic.testStop");
        } else {
          setMicTesting(true);
          void call("mic.testStart").catch((e) => { setMicTesting(false); setError(errorText(e)); });
        }
      }}
    >
      {micTesting ? "Stop test" : "Test mic"}
    </button>
  );
  const micMeter = micTesting && <MicCheck level={micTestLevel?.level ?? 0} status={micTestLevel?.status} />;

  const DICT_TABS = [["general", "General", "dictation"], ["writing", "Writing", "writing"], ["vocabulary", "Vocabulary", "vocabulary"]] as const;

  return (
    <section className="col set-page">
      <SettingsHead title={meta.title} sub={meta.sub} onBack={onBack} />

      {dictTab && (
        <div className="set-tabs" role="tablist" aria-label="Dictation settings">
          {DICT_TABS.map(([id, label, target], i) => (
            <button
              key={id}
              type="button"
              role="tab"
              id={`dict-tab-${id}`}
              className="set-tab"
              aria-selected={dictTab === id}
              tabIndex={dictTab === id ? 0 : -1}
              onClick={() => onNavigate?.(target)}
              onKeyDown={(e) => {
                if (e.key !== "ArrowRight" && e.key !== "ArrowLeft") return;
                e.preventDefault();
                const next = DICT_TABS[(i + (e.key === "ArrowRight" ? 1 : DICT_TABS.length - 1)) % DICT_TABS.length]!;
                onNavigate?.(next[2]);
                requestAnimationFrame(() => document.getElementById(`dict-tab-${next[0]}`)?.focus());
              }}
            >
              {label}
            </button>
          ))}
        </div>
      )}

      {error && (
        <div className="scr-err" role="alert">
          <span>{error}</span>
          <button className="btn g sm" type="button" onClick={load}>Retry</button>
        </div>
      )}

      <div className="set-body">
        {page === "general" && (
          <>
            <div className="set-card">
              <span className="eyebrow">Software Updates</span>
              <div className="set">
                <div>
                  <b>{updateState?.title ?? (updateState?.available ? `Update available${updateState.displayVersion ? ` (${updateState.displayVersion})` : ""}` : "Up to date")}</b>
                  <small>{updateState?.subtitle ?? (updateState?.version ? `Version ${updateState.version}` : byPlatform("Check Sparkle for new Resonant releases.", "Check for new Resonant releases."))}</small>
                </div>
                <div className="wr-link-acts">
                  {updateState?.canRelaunch && (
                    <button
                      className="btn p sm"
                      type="button"
                      onClick={() => void call("app.relaunchForUpdate")}
                    >
                      Restart to update
                    </button>
                  )}
                  <button
                    className="btn s sm"
                    type="button"
                    disabled={checkingUpdate}
                    onClick={() => {
                      setCheckingUpdate(true);
                      void call("app.checkForUpdates").finally(() => setCheckingUpdate(false));
                    }}
                  >
                    {checkingUpdate ? "Checking…" : "Check for updates"}
                  </button>
                </div>
              </div>
              {renderToggle("betaUpdates", "Beta updates", "Get new builds first, with small delta downloads.")}
            </div>

            <div className="set-card">
              <span className="eyebrow">Application</span>
              {renderToggle("showInDock", byPlatform("Show in Dock", "Show in taskbar"), byPlatform("Off keeps Resonant in the menu bar only.", "Off keeps Resonant in the system tray only."))}
              {renderToggle("launchAtLogin", "Open at login", "Ready the moment you press your trigger key.")}
              <div className="set">
                <div>
                  <b>Welcome guide &amp; practice</b>
                  <small>Revisit permissions, hotkey setup, and voice test.</small>
                </div>
                <button
                  className="btn s sm"
                  type="button"
                  onClick={() => void call("onboarding.reopen", { step: "welcome" })}
                >
                  Reopen setup…
                </button>
              </div>
            </div>

            <div className="set-card">
              <span className="eyebrow">Sidebar</span>
              {(
                [
                  ["home", "Home", "Always pinned in your sidebar."],
                  ["dictation", "Dictations", "Quick view of your recent dictations."],
                  ["command", "Commands", "Voice commands routed to AI coding tools."],
                  ["meeting", "Meetings", "Recorded calls and calendar events."],
                  ["memo", "Memos", "Short voice memos recorded hands-free."],
                ] as const
              ).map(([key, label, hint]) => {
                const isHome = key === "home";
                const hiddenList = s?.sidebarHiddenShortcuts ?? [];
                const visible = isHome || !hiddenList.includes(key);
                return (
                  <div className="set" key={key}>
                    <div>
                      <b>{label}</b>
                      <small>{hint}</small>
                    </div>
                    <Switch.Root
                      className="sw"
                      aria-label={label}
                      checked={visible}
                      disabled={!s || isHome}
                      onCheckedChange={(checked) => {
                        if (isHome) return;
                        const nextHidden = checked
                          ? hiddenList.filter((x) => x !== key)
                          : [...new Set([...hiddenList, key])];
                        update({ sidebarHiddenShortcuts: nextHidden });
                      }}
                    >
                      <Switch.Thumb className="sw-th" />
                    </Switch.Root>
                  </div>
                );
              })}
            </div>

            <div className="set-card">
              <span className="eyebrow">{byPlatform("Notch & Overlay", "Overlay")}</span>
              {s && activeIndicatorStyle !== "notch" && (
                <p className="di-hint">
                  {byPlatform(
                    "The notch is hidden automatically while dictation uses another indicator. It only appears if meetings use Top Notch or Hot Mic is active.",
                    "The top overlay is hidden automatically while dictation uses another indicator. It only appears if meetings use Top Bar or Hot Mic is active.",
                  )}
                </p>
              )}
              {renderToggle("notchHidden", byPlatform("Hide notch indicator", "Hide top overlay"), "Hide the pill at the top of the screen while idle.")}
              {renderToggle("notchIdleVisible", "Show indicator when idle", byPlatform("Keep a quiet presence at the notch even when not recording.", "Keep a quiet presence at the top of the screen even when not recording."))}
              <div className="set">
                <div>
                  <b>Overlay style</b>
                  <small>Minimal stays compact; Expanded shows live transcript preview.</small>
                </div>
                <div className="set-seg" role="group" aria-label="Overlay style">
                  <button
                    type="button"
                    className="set-seg-btn"
                    aria-pressed={(s?.overlayMode ?? "notch") === "notch"}
                    disabled={!s}
                    onClick={() => update({ overlayMode: "notch" })}
                  >
                    Minimal
                  </button>
                  <button
                    type="button"
                    className="set-seg-btn"
                    aria-pressed={s?.overlayMode === "panel"}
                    disabled={!s}
                    onClick={() => update({ overlayMode: "panel" })}
                  >
                    Expanded
                  </button>
                </div>
              </div>
              {renderToggle(
                "recoverableDictationIssueNoticesEnabled",
                "Show recoverable issue notices",
                "Alert when dictation recovers from short audio or accessibility interruptions.",
              )}
              <div className="set">
                <div>
                  <b>{byPlatform("Notch orb color", "Orb color")}</b>
                  <small>
                    {s?.currentLevelName
                      ? `Level ${s.currentLevelNumber ?? 1} (${s.currentLevelName}) — ${s.totalWords?.toLocaleString() ?? 0} words`
                      : "Unlock additional colors as you dictate more words."}
                  </small>
                </div>
                <div className="wr-link-acts">
                  <div className="set-orbs" role="radiogroup" aria-label={byPlatform("Notch orb hue", "Orb hue")}>
                    {(s?.levelColors ?? []).map((c) => {
                      const active = Math.abs((s?.dictationOrbHue ?? s?.defaultOrbHue ?? 0.6) - c.hue) < 0.015;
                      return (
                        <button
                          key={c.index}
                          type="button"
                          className={`set-orb ${active ? "on" : ""} ${!c.unlocked ? "locked" : ""}`}
                          style={{ background: c.hex }}
                          title={c.unlocked ? `${c.name} (${c.abbreviation})` : `${c.name} — unlock at ${c.minWords.toLocaleString()} words`}
                          aria-label={c.name}
                          aria-checked={active}
                          disabled={!c.unlocked}
                          onClick={() => update({ dictationOrbHue: c.hue })}
                        >
                          {!c.unlocked && <span className="set-orb-lock">•</span>}
                        </button>
                      );
                    })}
                  </div>
                  <button
                    type="button"
                    className="btn g sm"
                    disabled={!s}
                    onClick={() => update({ dictationOrbHue: s?.defaultOrbHue ?? 0.6 })}
                  >
                    Reset
                  </button>
                </div>
              </div>
            </div>

            <div className="set-card">
              <span className="eyebrow">Feedback Sounds</span>
              {renderToggle("soundsEnabled", "Play feedback sounds", "Subtle audio cues when dictation starts and stops.")}
              <div className="set">
                <div>
                  <b>Sound volume</b>
                  <small>Volume for start and stop chimes.</small>
                </div>
                <div className="set-slider-wrap">
                  <input
                    className="set-slider"
                    type="range"
                    min={0}
                    max={1}
                    step={0.05}
                    aria-label="Sound volume"
                    disabled={!s || !s.soundsEnabled}
                    value={s?.soundsVolume ?? 0.5}
                    onChange={(e) => update({ soundsVolume: Number(e.target.value) })}
                  />
                  <span className="set-slider-val">{Math.round((s?.soundsVolume ?? 0.5) * 100)}%</span>
                </div>
              </div>
            </div>
          </>
        )}

        {supportPage && <CommunityCard />}

        {supportPage && <SupportRequestCard />}

        {supportPage && (
          <div className="set-card">
            <span className="eyebrow">Test your setup</span>
            <div className="set">
              <div>
                <b>Test microphone</b>
                <small>Speak normally and watch the level move.</small>
              </div>
              {micTestButton}
            </div>
            {micMeter}
            {pasteTestRow}
          </div>
        )}

        {supportPage && <LocalBackupCard onOpenImport={onOpenImport} />}

        {supportPage && (
          // Only support asks for this, so it stays folded until opened (or deep-linked).
          <details className="set-card set-more" id="diagnostics" open={page === "diagnostics" || initialAnchor === "diagnostics" || undefined}>
            <summary>
              <span className="eyebrow">Diagnostic report</span>
              <small>Only if support asks for it</small>
              <span className="set-more-chev" aria-hidden="true"><Icons.chevDown /></span>
            </summary>
            <div className="set">
              <div>
                <b>Export diagnostic report</b>
                <small>A text file to attach to a support request. You choose where it’s saved; nothing is sent.</small>
              </div>
              <button className="btn s sm" type="button" onClick={exportDiagnostics}>
                {diagSent ? <><Icons.check />Exported</> : "Export…"}
              </button>
            </div>
            <div className="diag-cols">
              <div>
                <small className="diag-h">Included</small>
                <ul className="diag-list">
                  <li>Last 30 minutes of app logs</li>
                  <li>{byPlatform("App, macOS and Mac model", "App, Windows version and PC model")}</li>
                  <li>Speech model and permissions</li>
                </ul>
              </div>
              <div>
                <small className="diag-h">Left out</small>
                <ul className="diag-list">
                  <li>Your words and transcripts</li>
                  <li>Spoken commands and prompts</li>
                  <li>Microphone names, links, file paths</li>
                </ul>
              </div>
            </div>
          </details>
        )}

        {dictTab === "writing" && (
          <WritingScreen s={s} onUpdate={update} onBack={onBack} initialAnchor={initialAnchor} embedded />
        )}

        {dictTab === "vocabulary" && <VocabularyScreen embedded initialAnchor={initialAnchor} />}

        {page === "dictation" && (
          <>
            <div className="set-card">
              <span className="eyebrow">Hotkey &amp; Indicator</span>
              <div className="set">
                <div>
                  <b>Trigger key</b>
                  <small>Press this key anywhere to dictate into the active app.</small>
                </div>
                <span className="set-select-wrap">
                  <select
                    className="set-select"
                    aria-label="Trigger key"
                    disabled={!s || triggerOptions.length < 2}
                    value={s?.hotkeyTrigger ?? ""}
                    onChange={(e) => update({ hotkeyTrigger: e.target.value })}
                  >
                    {s && !triggerInOptions && <option value={s.hotkeyTrigger}>{displayKeyLabel(triggerLabel)}</option>}
                    {triggerOptions.map((o) => (
                      <option key={o.id} value={o.id}>{displayKeyLabel(o.label)}</option>
                    ))}
                  </select>
                  <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
                </span>
              </div>

              <div className="set">
                <div>
                  <b>Activation mode</b>
                  <small>Hold to talk, or tap once to start and tap again to finish.</small>
                </div>
                <div className="set-seg" role="group" aria-label="Activation mode">
                  <button
                    type="button"
                    className="set-seg-btn"
                    aria-pressed={(s?.hotkeyMode ?? "hold") === "hold"}
                    disabled={!s}
                    onClick={() => update({ hotkeyMode: "hold" })}
                  >
                    Hold
                  </button>
                  <button
                    type="button"
                    className="set-seg-btn"
                    aria-pressed={s?.hotkeyMode === "toggle"}
                    disabled={!s}
                    onClick={() => update({ hotkeyMode: "toggle" })}
                  >
                    Toggle
                  </button>
                </div>
              </div>

              {showsSpacebarLockToggle(s) &&
                renderToggle(
                  "hotkeyHoldLockEnabled",
                  isHoldMode ? "Spacebar hands-free lock" : "Spacebar hands-free memo lock",
                  isHoldMode
                    ? `While holding to talk, tap Space to keep recording after releasing ${triggerKeyText}.`
                    : `While holding ${triggerKeyText} + ${byPlatform("Control", "Ctrl")} for a memo, tap Space to keep recording after releasing.`,
                )}
              {isHoldMode &&
                renderToggle(
                  "hotkeyDoubleTapLockEnabled",
                  `Double-tap ${triggerKeyText} for hands-free`,
                  `Tap ${triggerKeyText} twice to start dictating without holding. Tap ${triggerKeyText} again to stop.`,
                )}
              <div className="set">
                <div>
                  <b>Microphone indicator</b>
                  <small>
                    {s ? `${dictationIndicatorOptions(s.hasHardwareNotch).find((o) => o.id === activeIndicatorStyle)?.label}. ` : ""}
                    Where Resonant shows it’s listening. See all nine in Indicators.
                  </small>
                </div>
                <button type="button" className="btn s sm" onClick={() => onNavigate?.("indicators")}>
                  Open Indicators
                  <Icons.chev />
                </button>
              </div>
              {renderToggle(
                "liveTranscriptPreviewEnabled",
                "Live preview on the indicator",
                "Show your words on the pill, orb or notch as you speak, before they are pasted.",
              )}
              {renderToggle(
                "liveFieldStreamingEnabled",
                "Type live into the text field (Beta)",
                "Off by default. Types words into the text field as you speak and cleans them up when you finish. In apps that don't allow this, they appear next to the cursor.",
              )}

              <div className="set">
                <div>
                  <b>Backup trigger keys</b>
                  <small>Additional keys that also trigger dictation alongside your primary key.</small>
                </div>
                <div className="set-pills" role="group" aria-label="Backup trigger keys">
                  {triggerOptions
                    .filter((o) => o.id !== s?.hotkeyTrigger)
                    .map((o) => {
                      const active = Boolean(s?.hotkeyAlternateTriggers?.includes(o.id));
                      return (
                        <button
                          key={o.id}
                          type="button"
                          className={`set-pill ${active ? "on" : ""}`}
                          aria-pressed={active}
                          disabled={!s}
                          onClick={() => {
                            const cur = s?.hotkeyAlternateTriggers ?? [];
                            const next = active ? cur.filter((id) => id !== o.id) : [...cur, o.id];
                            update({ hotkeyAlternateTriggers: next });
                          }}
                        >
                          {displayKeyLabel(o.label)}
                        </button>
                      );
                    })}
                </div>
              </div>

              {s?.fnFallbackReason && (
                <div className="set-warn" role="status">
                  {localizeCopy(s.fnFallbackReason)}
                </div>
              )}
            </div>

            <div className="set-card">
              <span className="eyebrow">Output &amp; Delivery</span>
              {renderToggle("copyToClipboardEnabled", "Copy to clipboard", "Keep dictated text on the clipboard after pasting.")}
              {renderToggle("autoSendEnabled", "Auto-press Enter", "Submit text automatically right after pasting.")}
              <div className="set">
                <div>
                  <b>Paste delivery mode</b>
                  <small>How Resonant inserts finished dictations into focused apps.</small>
                </div>
                <span className="set-select-wrap">
                  <select
                    className="set-select"
                    aria-label="Paste delivery mode"
                    disabled={!s}
                    value={s?.pasteDeliveryMode ?? "auto"}
                    onChange={(e) => update({ pasteDeliveryMode: e.target.value })}
                  >
                    <option value="auto">Automatic</option>
                    <option value="clipboard">Clipboard Paste ({modShortcut("V")})</option>
                    <option value="direct_typing">Direct Typing</option>
                    <option value="accessibility">{byPlatform("Accessibility API", "UI Automation")}</option>
                  </select>
                  <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
                </span>
              </div>
              {pasteTestRow}
            </div>

            <div className="set-card">
              <span className="eyebrow">Shortcuts</span>
              <div className="kbd-grid compact">
                {dictationShortcuts.map((item) => (
                  <div className="kbd-row" key={item.id}>
                    <div className="kbd-row-text">
                      <b>{item.label}</b>
                    </div>
                    <Keys verb={item.prefix} keys={item.keys} />
                  </div>
                ))}
              </div>
            </div>

            <div className="set-card">
              <span className="eyebrow">Input &amp; Language</span>
              <div className="set">
                <div>
                  <b>Microphone</b>
                  <small>Audio input used for dictation and voice memos.</small>
                </div>
                <span className="set-select-wrap">
                  <select
                    className="set-select"
                    aria-label="Microphone"
                    disabled={!s}
                    value={s?.inputDeviceUID ? s.inputDeviceUID : (s?.followSystemMicrophone ? "__system__" : "__auto__")}
                    onChange={(e) => {
                      const v = e.target.value;
                      if (v === "__auto__") {
                        update({ microphoneSelection: "automatic", inputDeviceUID: null, followSystemMicrophone: false });
                      } else if (v === "__system__") {
                        update({ microphoneSelection: "systemDefault", inputDeviceUID: null, followSystemMicrophone: true });
                      } else {
                        update({ microphoneSelection: v, inputDeviceUID: v });
                      }
                    }}
                  >
                    <option value="__auto__">Automatic (priority order)</option>
                    <option value="__system__">System Default</option>
                    {s?.inputDeviceUID && !selectedMicInList && (
                      <option value={s.inputDeviceUID}>Unavailable microphone</option>
                    )}
                    {(s?.availableMics ?? []).map((mic) => (
                      <option key={mic.uid} value={mic.uid}>
                        {mic.name}
                      </option>
                    ))}
                  </select>
                  <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
                </span>
              </div>

              <div className="set">
                <div>
                  <b>Refresh microphones &amp; live test</b>
                  <small>{s?.inputRoutingMessage ?? "Reorder automatic priority below or test your active microphone."}</small>
                </div>
                <div className="wr-link-acts">
                  {micTestButton}
                  <button
                    type="button"
                    className="btn g sm"
                    onClick={() => void call("mic.refresh").then(setS).catch((e) => setError(errorText(e)))}
                  >
                    Refresh
                  </button>
                </div>
              </div>
              {micMeter}

              {(s?.microphonePriorityUIDs?.length ?? 0) > 0 && (
                <div className="wr-subblock">
                  <span className="eyebrow">Automatic Priority Order</span>
                  <div className="mic-list">
                    {(s?.microphonePriorityUIDs ?? []).map((uid, idx, arr) => {
                      const liveMic = s?.availableMics.find((m) => m.uid === uid);
                      const name = liveMic?.name ?? s?.microphoneDeviceNames?.[uid] ?? uid;
                      const connected = Boolean(liveMic);
                      const move = (dir: -1 | 1) => {
                        const target = idx + dir;
                        if (target < 0 || target >= arr.length) return;
                        const next = [...arr];
                        const [item] = next.splice(idx, 1);
                        next.splice(target, 0, item!);
                        void call("mic.reorder", { uids: next }).then(setS).catch((e) => setError(errorText(e)));
                      };
                      return (
                        <div className="mic-row" key={uid}>
                          <div className="mic-row-info">
                            <b>
                              {name}
                              {!connected && <span className="set-badge warn">Disconnected</span>}
                            </b>
                            <small>{uid === s?.resolvedInputDeviceName || liveMic?.name === s?.resolvedInputDeviceName ? "Currently active" : connected ? "Available" : "Remembered"}</small>
                          </div>
                          <div className="mic-row-acts">
                            <button type="button" className="btn g sm" disabled={idx === 0} onClick={() => move(-1)} aria-label={`Move ${name} up`}>↑</button>
                            <button type="button" className="btn g sm" disabled={idx === arr.length - 1} onClick={() => move(1)} aria-label={`Move ${name} down`}>↓</button>
                            {!connected && (
                              <button
                                type="button"
                                className="btn g sm"
                                onClick={() => void call("mic.forget", { uid }).then(setS).catch((e) => setError(errorText(e)))}
                              >
                                Forget
                              </button>
                            )}
                          </div>
                        </div>
                      );
                    })}
                  </div>
                </div>
              )}

              <div className="set">
                <div>
                  <b>Transcription language</b>
                  <small>Choose Auto-detect or lock transcription to a single language.</small>
                </div>
                <span className="set-select-wrap">
                  <select
                    className="set-select"
                    aria-label="Transcription language"
                    disabled={!s}
                    value={s?.transcriptionLanguage ?? "auto"}
                    onChange={(e) => update({ transcriptionLanguage: e.target.value })}
                  >
                    {s?.transcriptionLanguage && !selectedLangInList && (
                      <option value={s.transcriptionLanguage}>{s.transcriptionLanguage}</option>
                    )}
                    {LANGUAGES.map((lang) => (
                      <option key={lang.code} value={lang.code}>
                        {lang.label}
                      </option>
                    ))}
                  </select>
                  <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
                </span>
              </div>
            </div>

            <div className="set-card">
              <span className="eyebrow">Audio &amp; Trigger Behavior</span>
              {renderToggle("duckSystemAudioWhileRecording", "Duck system audio", "Lower other system audio while your microphone is active.")}
              {renderToggle("lowLatencyMode", "Low-latency capture", "Keep the audio engine warm for instant trigger response.")}
              {renderToggle("hotMicEnabled", "Hot-word activation", "Listen for a wake phrase hands-free.")}
              {s?.hotMicEnabled && (
                <div className="set">
                  <div>
                    <b>Wake phrase</b>
                    <small>Spoken phrase that starts dictation when hot-word is enabled.</small>
                  </div>
                  <div className="wr-link-acts">
                    <input
                      className="ai-input narrow"
                      value={hotWordDraft}
                      onChange={(e) => setHotWordDraft(e.target.value)}
                      placeholder="Hey Resonant"
                      aria-label="Wake phrase"
                    />
                    <button
                      type="button"
                      className="btn s sm"
                      onClick={() => update({ hotWord: hotWordDraft.trim() })}
                    >
                      Save
                    </button>
                  </div>
                </div>
              )}
            </div>

            <div className="set-card">
              <span className="eyebrow">Speech model</span>
              <div className="set">
                <div>
                  <b>Choose the model that writes your words</b>
                  <small>Every model runs on {thisDevice()}, offline. Get a recommendation for your language in Speech Models.</small>
                </div>
                <button type="button" className="btn s sm" onClick={() => onNavigate?.("speech-models")}>
                  <Icons.speech />Speech Models
                </button>
              </div>
            </div>
          </>
        )}

        {page === "memos" && (
          <>
            <div className="set-card">
              <span className="eyebrow">Shortcuts</span>
              <p className="set-card-desc">
                Capture quick voice notes from any app without pasting into your cursor.
              </p>
              {!memoAvailable ? (
                <div className="kbd-grid">
                  <div className="kbd-row">
                    <div className="kbd-row-text">
                      <b>Memo shortcut is off</b>
                      <small>Control is one of your trigger keys, so it can’t also start a memo. Choose another trigger key in Dictation to use it.</small>
                    </div>
                  </div>
                </div>
              ) : (
                <>
                  <div className="kbd-grid">
                    <div className="kbd-row">
                      <div className="kbd-row-text">
                        <b>Hold &amp; record a memo</b>
                        <small>
                          {memoIsCornerPair && memoOnCorner
                            ? "Hold fn and Control, the two keys in the bottom-left corner of your keyboard."
                            : `Hold ${chordName(memoKeys)} while you talk; let go to save.`}
                        </small>
                      </div>
                      <Keys keys={memoKeys} />
                    </div>

                    {(s?.hotkeyHoldLockEnabled !== false) && (
                      <div className="kbd-row" onPointerEnter={() => setMemoChord("lock")} onPointerLeave={() => setMemoChord("memo")}>
                        <div className="kbd-row-text">
                          <b>Lock hands-free recording</b>
                          <small>Tap Space while holding to keep recording after you let go.</small>
                        </div>
                        <Keys keys={memoLockKeys} />
                      </div>
                    )}
                  </div>
                  {memoOnCorner && (
                    <KeyboardCorner keys={memoChord === "lock" && s?.hotkeyHoldLockEnabled !== false ? memoLockKeys : memoKeys} />
                  )}
                </>
              )}
            </div>

            <div className="set-card">
              <span className="eyebrow">Recording &amp; Streaming</span>
              {renderToggle(
                "memoLiveTranscriptPreviewEnabled",
                "Live text streaming",
                "Stream live text while recording memos. Turn off to keep the preview quiet until you finish.",
              )}
              {renderToggle(
                "saveAudioEnabled",
                "Save audio",
                "Keep local audio files alongside transcripts so you can replay memos later.",
              )}
            </div>
          </>
        )}

        {page === "meetings" && (
          <>
            <div className="set-card">
              <span className="eyebrow">Calendar &amp; Detection</span>
              {renderToggle(
                "meetingRecordingEnabled",
                "Enable meeting recording",
                "Detect calls and allow capturing dual-stream meeting audio and notes.",
              )}
              <CalendarRow onChanged={load} />

              {renderToggle(
                "meetingJoinPromptEnabled",
                "Meeting join prompt",
                "Offer to start recording when a call or meeting app opens.",
              )}
              {renderToggle(
                "meetingAutoStartEnabled",
                "Auto-start recording",
                "Begin capturing automatically when a detected call starts.",
              )}
              {renderToggle(
                "meetingAutoStopEnabled",
                "Auto-stop recording",
                "Finish and write up notes automatically when the call ends.",
              )}
              {renderToggle(
                "meetingUseCalendarHints",
                "Use calendar hints",
                "Match active calls with calendar titles and participants.",
              )}
            </div>

            <div className="set-card">
              <span className="eyebrow">While Recording</span>
              <div className="set">
                <div>
                  <b>Recording indicator</b>
                  <small>
                    {s ? `${meetingIndicatorOptions(s.hasHardwareNotch).find((o) => o.id === resolvedMeetingIndicatorStyle(s))?.label}. ` : ""}
                    Shows the time and which microphone a meeting records. Hidden from screen sharing.
                  </small>
                </div>
                <button type="button" className="btn s sm" onClick={() => onNavigate?.("indicators")}>
                  Open Indicators
                  <Icons.chev />
                </button>
              </div>
            </div>

            <MeetingModelsCards language={s?.transcriptionLanguage ?? "auto"} onOpenSpeechModels={() => onNavigate?.("speech-models")} />

            <div className="set-card">
              <span className="eyebrow">Audio &amp; Notes</span>
              <div className="set">
                <div>
                  <b>Use fixed meeting microphone</b>
                  <small>
                    {s?.meetingUseSelectedMicrophone
                      ? `Fixed mic (${selectedMicName}) instead of following the active call.`
                      : "Off: Auto-detect active call mic automatically."}
                  </small>
                </div>
                <Switch.Root
                  className="sw"
                  checked={Boolean(s?.meetingUseSelectedMicrophone)}
                  disabled={!s}
                  onCheckedChange={(v) => update({ meetingUseSelectedMicrophone: v })}
                  aria-label="Use fixed meeting microphone"
                >
                  <Switch.Thumb className="sw-th" />
                </Switch.Root>
              </div>

              {renderToggle(
                "pauseMediaWhileRecording",
                "Pause media while recording",
                "Automatically pause Music or video playback when a meeting starts.",
              )}

              {renderToggle(
                "meetingSaveAudio",
                "Save meeting audio",
                `Store local meeting recordings on ${thisDevice()} for playback and re-transcription.`,
              )}

              {renderToggle(
                "meetingSummarizationEnabled",
                "Generate AI meeting summaries",
                "Create structured summaries and action items once a meeting finishes.",
              )}

              <div className="set">
                <div>
                  <b>Summary detail style</b>
                  <small>How detailed generated summaries should be.</small>
                </div>
                <span className="set-select-wrap">
                  <select
                    className="set-select"
                    aria-label="Summary detail style"
                    disabled={!s}
                    value={s?.meetingSummaryStyle ?? "standard"}
                    onChange={(e) => update({ meetingSummaryStyle: e.target.value })}
                  >
                    <option value="standard">Standard</option>
                    <option value="decisionsActions">Decisions &amp; actions</option>
                    <option value="detailedNotes">Detailed notes</option>
                  </select>
                  <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
                </span>
              </div>

              <div className="set">
                <div>
                  <b>AI Engine for Notes &amp; Ask</b>
                  <small>Choose Gemini, Claude Code, Codex, Local AI, BYOK keys, or on-device processing.</small>
                </div>
                <div className="wr-link-acts">
                  <AIStatusPill compact task="meetings" onOpenSettings={() => onNavigate?.("ai")} />
                  <button
                    type="button"
                    className="btn s sm"
                    onClick={() => onNavigate?.("ai")}
                  >
                    Configure AI…
                  </button>
                </div>
              </div>

              {renderToggle(
                "meetingAutoOpenEnhancedNotes",
                "Open notes when ready",
                "Automatically bring up finished meeting notes after processing completes.",
              )}

              {renderToggle(
                "peopleGravatarLookupEnabled",
                "Attendee profile photos",
                "Look up public avatars and company marks for meeting participants.",
              )}

              <div className="set" style={{ alignItems: "flex-start" }}>
                <div>
                  <b>Your emails</b>
                  <small>Excluded from People, Companies, and attendee counts across meetings.</small>
                </div>
                <SelfEmailsEditor
                  emails={s?.selfEmails ?? []}
                  detected={s?.detectedSelfEmails ?? []}
                  disabled={!s}
                  onChange={(next) => update({ selfEmails: next })}
                />
              </div>

              <div className="set">
                <div>
                  <b>Default note template</b>
                  <small>Structure used when summarizing finished meetings.</small>
                </div>
                <div className="wr-link-acts">
                  <span className="set-select-wrap">
                    <select
                      className="set-select"
                      aria-label="Default note template"
                      disabled={!s}
                      value={s?.meetingDefaultTemplateID ?? ""}
                      onChange={(e) => update({ meetingDefaultTemplateID: e.target.value })}
                    >
                      {s?.meetingDefaultTemplateID && !selectedTemplateInList && (
                        <option value={s.meetingDefaultTemplateID}>{s.meetingDefaultTemplateID}</option>
                      )}
                      {(s?.templates ?? []).map((tpl) => (
                        <option key={tpl.id} value={tpl.id}>
                          {tpl.name}
                        </option>
                      ))}
                    </select>
                    <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
                  </span>
                  <button
                    type="button"
                    className="btn s sm"
                    onClick={() => setTemplateMgrOpen((o) => !o)}
                  >
                    {templateMgrOpen ? "Done" : "Manage…"}
                  </button>
                </div>
              </div>

              {templateMgrOpen && (
                <div className="wr-subblock">
                  <div className="ins-card-head">
                    <span className="eyebrow">Templates</span>
                    <button
                      type="button"
                      className="btn g sm"
                      onClick={() => {
                        setEditingTplId(null);
                        setTplName("");
                        setTplSummary("");
                        setTplPrompt("");
                      }}
                    >
                      New template
                    </button>
                  </div>
                  <div className="tpl-list">
                    {templates.map((tpl) => (
                      <div className={`tpl-row ${editingTplId === tpl.id ? "on" : ""}`} key={tpl.id}>
                        <div>
                          <b>{tpl.name}</b>
                          <small style={{ display: "block", color: "var(--ink-3)", fontSize: 11.5 }}>{tpl.summary || (tpl.isBuiltIn ? "Built-in" : "Custom")}</small>
                        </div>
                        <div className="wr-link-acts">
                          {!tpl.isBuiltIn && (
                            <>
                              <button
                                type="button"
                                className="btn g sm"
                                onClick={() => {
                                  setEditingTplId(tpl.id);
                                  setTplName(tpl.name);
                                  setTplSummary(tpl.summary);
                                  setTplPrompt(tpl.sections.map((sec) => `${sec.title}: ${sec.guidance}`).join("\n"));
                                }}
                              >
                                Edit
                              </button>
                              <button
                                type="button"
                                className="btn g sm"
                                onClick={() => void call("templates.delete", { id: tpl.id }).then((next) => { setTemplates(next); load(); })}
                              >
                                Delete
                              </button>
                            </>
                          )}
                        </div>
                      </div>
                    ))}
                  </div>
                  <form
                    className="tpl-editor"
                    onSubmit={(e) => {
                      e.preventDefault();
                      if (!tplName.trim()) return;
                      const parsedSections = parseCustomTemplateSections(tplPrompt, tplName.trim());
                      void call("templates.save", {
                        id: editingTplId ?? undefined,
                        name: tplName.trim(),
                        summary: tplSummary.trim(),
                        sections: parsedSections,
                      })
                        .then((next) => {
                          setTemplates(next);
                          setEditingTplId(null);
                          setTplName("");
                          setTplSummary("");
                          setTplPrompt("");
                          load();
                        })
                        .catch((err) => setError(errorText(err)));
                    }}
                  >
                    <input
                      className="ai-input"
                      placeholder="Template name"
                      value={tplName}
                      onChange={(e) => setTplName(e.target.value)}
                    />
                    <input
                      className="ai-input"
                      placeholder="Short description"
                      value={tplSummary}
                      onChange={(e) => setTplSummary(e.target.value)}
                    />
                    <textarea
                      className="tpl-textarea"
                      placeholder="Section guidance (what should be extracted?)"
                      value={tplPrompt}
                      onChange={(e) => setTplPrompt(e.target.value)}
                    />
                    <div className="wr-link-acts">
                      <button type="submit" className="btn p sm">{editingTplId ? "Update template" : "Create template"}</button>
                      {editingTplId && (
                        <button type="button" className="btn g sm" onClick={() => { setEditingTplId(null); setTplName(""); setTplSummary(""); setTplPrompt(""); }}>Cancel</button>
                      )}
                    </div>
                  </form>
                </div>
              )}
            </div>

            <div className="set-card">
              <AskTemplatesManager recipes={askRecipes} onRecipesChange={setAskRecipes} />
            </div>

            <div className="set-card">
              <span className="eyebrow">Voice ID &amp; Speaker Learning</span>
              {voice && (
                <div className="voice-ring-card">
                  <div
                    className="voice-progress"
                    style={{ "--pct": Math.round((voice.isRecording ? voice.progress : voice.hasVoiceProfile ? 1 : 0) * 100) } as React.CSSProperties}
                  >
                    <div className="voice-progress-inner">
                      {voice.isRecording ? `${Math.round(voice.elapsed)}s` : voice.hasVoiceProfile ? <Icons.check /> : `${voice.voiceprintCount}`}
                    </div>
                  </div>
                  <div style={{ flex: 1 }}>
                    <b style={{ display: "block", fontSize: 13 }}>
                      {voice.isRecording
                        ? "Speak naturally into your mic…"
                        : voice.hasVoiceProfile
                          ? "Your voice profile is enrolled"
                          : "No personal voice profile yet"}
                    </b>
                    <small style={{ color: "var(--ink-3)", fontSize: 12 }}>
                      {voice.errorMessage
                        ? voice.errorMessage
                        : voice.isRecording
                          ? `Record at least ${Math.round(voice.minimumDuration)}s of clear speech`
                          : `${voice.voiceprintCount} learned participant ${voice.voiceprintCount === 1 ? "voiceprint" : "voiceprints"}`}
                    </small>
                  </div>
                  <div className="wr-link-acts">
                    {voice.isRecording ? (
                      <>
                        <button
                          type="button"
                          className="btn p sm"
                          disabled={!voice.canStopAndSave || voice.isSaving}
                          onClick={() => void call("voice.enrollSave").then(setVoice).catch((e) => setError(errorText(e)))}
                        >
                          {voice.isSaving ? "Saving…" : "Save sample"}
                        </button>
                        <button
                          type="button"
                          className="btn g sm"
                          onClick={() => void call("voice.enrollCancel").then(setVoice)}
                        >
                          Cancel
                        </button>
                      </>
                    ) : (
                      <>
                        <button
                          type="button"
                          className="btn s sm"
                          disabled={!voice.selectedInputDeviceAvailable}
                          onClick={async () => {
                            // Voice ID needs the local speaker model; get it first, without asking.
                            if (!voice.speakerModelReady) await ensureSpeakerModels();
                            void call("voice.enrollStart").then(setVoice).catch((e) => setError(errorText(e)));
                          }}
                        >
                          {voice.hasVoiceProfile ? "Re-enroll voice" : "Enroll voice…"}
                        </button>
                        {voice.hasVoiceProfile && (
                          <button
                            type="button"
                            className="btn g sm"
                            onClick={() => void call("voice.deleteProfile").then(setVoice)}
                          >
                            Delete
                          </button>
                        )}
                      </>
                    )}
                  </div>
                </div>
              )}
              {renderToggle(
                "meetingVoiceprintLearningEnabled",
                "Remember participant voices",
                "Learn speaker voiceprints across meetings when you rename participants.",
              )}
              <div className="set">
                <div>
                  <b>Learned speaker voiceprints</b>
                  <small>Clear all saved speaker embeddings from {thisDevice()}.</small>
                </div>
                <button
                  type="button"
                  className="btn s sm"
                  onClick={() => void call("voice.resetVoiceprints").then(setVoice)}
                >
                  Reset voiceprints
                </button>
              </div>
            </div>

            <div className="set-card">
              <span className="eyebrow">Post-Meeting Webhooks</span>
              {renderToggle(
                "meetingWebhookEnabled",
                "Send webhook after meetings",
                "POST finished meeting metadata, notes, and transcript to your endpoint.",
              )}
              <div className="set">
                <div>
                  <b>Webhook URL</b>
                  <small>HTTPS endpoint receiving meeting JSON payloads.</small>
                </div>
                <div className="wr-link-acts">
                  <input
                    className="ai-input"
                    value={webhookUrlDraft}
                    onChange={(e) => setWebhookUrlDraft(e.target.value)}
                    placeholder="https://example.com/hooks/resonant"
                    aria-label="Webhook URL"
                  />
                  <button
                    type="button"
                    className="btn s sm"
                    disabled={!s}
                    onClick={() => update({ meetingWebhookURL: webhookUrlDraft.trim() })}
                  >
                    Save
                  </button>
                </div>
              </div>
              <div className="set">
                <div>
                  <b>Signing secret</b>
                  <small>Optional HMAC-SHA256 secret attached in the signature header.</small>
                </div>
                <div className="wr-link-acts">
                  <input
                    className="ai-input narrow mono"
                    type={showWebhookSecret ? "text" : "password"}
                    value={webhookSecretDraft}
                    onChange={(e) => setWebhookSecretDraft(e.target.value)}
                    placeholder="Optional secret"
                    aria-label="Webhook signing secret"
                  />
                  <button type="button" className="btn g sm" onClick={() => setShowWebhookSecret((v) => !v)}>
                    {showWebhookSecret ? "Hide" : "Show"}
                  </button>
                  <button
                    type="button"
                    className="btn s sm"
                    disabled={!s}
                    onClick={() => update({ meetingWebhookSecret: webhookSecretDraft })}
                  >
                    Save
                  </button>
                </div>
              </div>
              {webhooks.length > 0 && (
                <div className="wr-subblock">
                  <span className="eyebrow">Recent Deliveries</span>
                  <div className="wh-list">
                    {webhooks.slice(0, 8).map((d) => (
                      <div className="wh-row" key={d.id}>
                        <div>
                          <b>{d.state}</b>{d.lastStatusCode ? ` · HTTP ${d.lastStatusCode}` : ""}
                          <div style={{ color: "var(--ink-3)" }}>{d.webhookURL}{d.lastError ? ` — ${d.lastError}` : ""}</div>
                        </div>
                        <button
                          type="button"
                          className="btn g sm"
                          onClick={() => void call("webhooks.retry", { id: d.id }).then(setWebhooks)}
                        >
                          Retry
                        </button>
                      </div>
                    ))}
                  </div>
                </div>
              )}
            </div>

            {!isWindowsPlatform() && <LocalSyncCard />}

            {!isWindowsPlatform() && <AppleNotesCard />}
          </>
        )}

      </div>
    </section>
  );
}

/** The header every Settings page shares: page title and one line. */
export function SettingsHead({ title, count, sub, onBack }: { title: string; count?: string; sub?: string; onBack?: () => void }) {
  return (
    <div className="scr-head">
      <div className="scr-head-main">
        {onBack && (
          <button className="scr-back" type="button" onClick={onBack}>
            <Icons.back />
            Back to Home
          </button>
        )}
        <h1>{title}{count && <> <span>{count}</span></>}</h1>
        {sub && <p className="scr-sub">{sub}</p>}
      </div>
    </div>
  );
}

const ACCOUNT_KIND: Record<CalendarState["accounts"][number]["kind"], string> = {
  google: "Google", icloud: "iCloud", exchange: "Exchange", local: localizeCopy("On this Mac"), other: "Calendar",
};

type ScopedNotice = { kind: "ok" | "err"; text: string } | null;

const DISCORD = BRANDS.find((b) => b.id === "discord")!;

/** Discord: the fastest place to ask, and where new builds are announced. */
function CommunityCard() {
  return (
    <div className="set-card">
      <span className="eyebrow">Community</span>
      <div className="set">
        <div className="set-lead">
          <GlyphTile brand={DISCORD} size={32} />
          <div>
            <b>Resonant on Discord</b>
            <small>Ask questions, share how you use Resonant, and hear about new builds first.</small>
          </div>
        </div>
        <button className="btn s sm" type="button" onClick={() => void call("app.openCommunity")}>
          Join Discord
          <Icons.external />
        </button>
      </div>
    </div>
  );
}

function SupportRequestCard() {
  const [busy, setBusy] = useState<string | null>(null);
  const [supportNotice, setSupportNotice] = useState<ScopedNotice>(null);
  const [supportMsg, setSupportMsg] = useState("");
  const [supportEmail, setSupportEmail] = useState("");
  const [supportKind, setSupportKind] = useState<"bug" | "feature" | "support">("bug");

  const runSupportAction = async (fn: () => Promise<void>) => {
    setBusy("support");
    setSupportNotice(null);
    try {
      await fn();
    } catch (e) {
      setSupportNotice({ kind: "err", text: e instanceof Error ? e.message : String(e) });
    } finally {
      setBusy(null);
    }
  };

  return (
      <div className="set-card">
        <span className="eyebrow">Contact support</span>
        <div className="set set-stack">
          <div className="set-seg" role="group" aria-label="Request type">
            {(["bug", "feature", "support"] as const).map((k) => (
              <button
                key={k}
                type="button"
                className="set-seg-btn"
                aria-pressed={supportKind === k}
                onClick={() => setSupportKind(k)}
              >
                {k === "bug" ? "Bug" : k === "feature" ? "Feature" : "Question"}
              </button>
            ))}
          </div>

          <label className="field">
            <span className="field-l">Reply email</span>
            <input
              type="email"
              value={supportEmail}
              onChange={(e) => setSupportEmail(e.target.value)}
              placeholder="you@example.com"
            />
          </label>

          <label className="field">
            <span className="field-l">Details</span>
            <textarea
              rows={3}
              value={supportMsg}
              onChange={(e) => setSupportMsg(e.target.value)}
              placeholder="Describe what happened or what you'd like improved…"
            />
          </label>

          <div className="set-end">
            {supportMsg.trim().length > 0 && supportMsg.trim().length < 3 && (
              <small>Add a bit more detail before sending.</small>
            )}
            <button
              className="btn p sm"
              type="button"
              disabled={busy !== null || supportMsg.trim().length < 3 || !supportEmail.trim()}
              onClick={() =>
                void runSupportAction(async () => {
                  const receipt = await call("support.submit", {
                    kind: supportKind,
                    severity: supportKind === "bug" ? "should-fix" : undefined,
                    message: supportMsg.trim(),
                    email: supportEmail.trim(),
                  });
                  setSupportMsg("");
                  setSupportNotice({ kind: "ok", text: `Sent — we got your request (${receipt.ticketId}).` });
                })
              }
            >
              {busy === "support" ? "Sending…" : "Send"}
            </button>
          </div>

          {supportNotice && (
            supportNotice.kind === "err" ? (
              <div className="scr-err" role="alert">{supportNotice.text}</div>
            ) : (
              <small role="status">{supportNotice.text}</small>
            )
          )}
        </div>
      </div>
  );
}

function LocalBackupCard({ onOpenImport }: { onOpenImport: () => void }) {
  const [busy, setBusy] = useState<string | null>(null);
  const [backupNotice, setBackupNotice] = useState<ScopedNotice>(null);

  const runBackupAction = async (key: string, fn: () => Promise<void>) => {
    setBusy(key);
    setBackupNotice(null);
    try {
      await fn();
    } catch (e) {
      setBackupNotice({ kind: "err", text: e instanceof Error ? e.message : String(e) });
    } finally {
      setBusy(null);
    }
  };

  return (
      <div className="set-card">
        <span className="eyebrow">Backup &amp; import</span>

        <div className="set">
          <div>
            <b>Local vault</b>
            <small>Free, offline, and open source. Your recordings, transcripts, and dictionary stay on {thisDevice()}.</small>
          </div>
          <button
            className="btn s sm"
            type="button"
            disabled={busy !== null}
            onClick={() => void call("vault.reveal")}
          >
            {revealLabel()}
          </button>
        </div>

        <div className="set">
          <div>
            <b>Settings &amp; dictionary backup</b>
            <small>Export a .resonantbackup file to back up or move to a new {deviceName()} — 100% offline, no account needed.</small>
          </div>
          <div className="set-actions">
            <button
              className="btn p sm"
              type="button"
              disabled={busy !== null}
              onClick={() =>
                void runBackupAction("export", async () => {
                  const res = await call("backup.exportLocal");
                  if (!res.cancelled && res.ok) {
                    setBackupNotice({ kind: "ok", text: res.message ?? "Backup exported." });
                  }
                })
              }
            >
              {busy === "export" ? "Exporting…" : "Export backup…"}
            </button>
            <button
              className="btn g sm"
              type="button"
              disabled={busy !== null}
              onClick={() =>
                void runBackupAction("import", async () => {
                  const res = await call("backup.importLocal");
                  if (!res.cancelled && res.ok) {
                    setBackupNotice({ kind: "ok", text: res.message ?? "Backup restored." });
                  }
                })
              }
            >
              {busy === "import" ? "Importing…" : "Import backup…"}
            </button>
          </div>
        </div>

        <div className="set">
          <div>
            <b>Import from other apps</b>
            <small>Bring in dictation and meeting history from other apps.</small>
          </div>
          <button className="btn s sm" type="button" onClick={onOpenImport}>
            <Icons.download />
            Import…
          </button>
        </div>

        {backupNotice && (
          <div className="set">
            {backupNotice.kind === "err" ? (
              <div className="scr-err" role="alert">{backupNotice.text}</div>
            ) : (
              <small role="status">{backupNotice.text}</small>
            )}
          </div>
        )}
      </div>
  );
}

/** What the mic test monitor reports, in words. */
const MIC_STATUS: Record<string, { text: string; ok: boolean }> = {
  pickingUpAudio: { text: "Hearing you", ok: true },
  noSignal: { text: "No sound yet. Speak, or check the microphone.", ok: false },
  permissionRequired: { text: "Microphone access is off in System Settings.", ok: false },
  unavailable: { text: "This microphone isn’t available right now.", ok: false },
};
const MIC_SEGMENTS = 24;

/** Live mic level as a row of segments, with the monitor's status in plain words. */
function MicCheck({ level, status }: { level: number; status?: string }) {
  const lit = Math.round(Math.min(1, Math.max(0, level)) * MIC_SEGMENTS);
  const known = status ? MIC_STATUS[status] : undefined;
  return (
    <div className="test-out">
      <div className="mic-seg" aria-hidden="true">
        {Array.from({ length: MIC_SEGMENTS }, (_, i) => <span key={i} className={i < lit ? "on" : undefined} />)}
      </div>
      <span className={"test-msg" + (known && !known.ok ? " warn" : "")} role="status">
        <span className={"set-dot" + (known?.ok ? " on" : "")} aria-hidden="true" />
        {known ? localizeCopy(known.text) : "Listening…"}
      </span>
    </div>
  );
}

/** The last paste test, as one line: what happened and where. */
function PasteResult({ report }: { report: PasteDiagnosticReport }) {
  const where = report.targetApplicationName ? ` into ${report.targetApplicationName}` : "";
  const why = !report.accessibilityTrusted
    ? byPlatform("Resonant needs Accessibility access in System Settings.", "Windows blocked typing into that app. If it runs as administrator, run Resonant as administrator too.")
    : report.secureInputActive
      ? "A password field or secure input was blocking typing."
      : report.failureType ?? "Unknown reason";
  return (
    <div className="test-out">
      <span className={"test-msg" + (report.deliverySucceeded ? "" : " warn")} role="status">
        {report.deliverySucceeded ? <Icons.check /> : <Icons.x />}
        {report.deliverySucceeded ? `Pasted${where}` : `Couldn’t paste${where}. ${why}`}
        <span className="test-meta">{report.deliveryMode}</span>
      </span>
    </div>
  );
}

/** Calendar: connect it, and see which accounts (Google, iCloud, Exchange)
 *  Resonant reads. Accounts come from macOS Calendar's Internet Accounts. */
function CalendarRow({ onChanged }: { onChanged: () => void }) {
  const [cal, setCal] = useState<CalendarState | null>(null);
  const [busy, setBusy] = useState(false);
  const refresh = useCallback(() => call("calendar.state").then(setCal).catch(() => undefined), []);
  useEffect(() => {
    refresh();
    // Coming back from System Settings after allowing access.
    const onFocus = () => { refresh(); };
    addEventListener("focus", onFocus);
    return () => removeEventListener("focus", onFocus);
  }, [refresh]);

  const connect = async () => {
    setBusy(true);
    try { setCal(await call("calendar.connect")); onChanged(); } finally { setBusy(false); }
  };

  const on = cal?.status === "authorized";
  const hasGoogle = cal?.accounts.some((a) => a.kind === "google");
  const today = cal ? (cal.eventsToday === 0 ? "No meetings today" : cal.eventsToday === 1 ? "1 meeting today" : `${cal.eventsToday} meetings today`) : "";
  return (
    <div className="set set-cal">
      <div className="set-cal-main">
        <div>
          <b>Calendar</b>
          <small>
            {!cal ? "Checking…"
              : on ? `${today}. Titles, people and join links come from here.`
              : cal.status === "denied" ? "Access is off. Turn it on in Privacy & Security › Calendars."
              : "See today’s meetings, who’s in them, and their join links."}
          </small>
        </div>
        {on ? (
          <span className="set-badge on"><span className="set-dot" aria-hidden="true" />Connected</span>
        ) : (
          <button className="btn s sm" type="button" onClick={connect} disabled={!cal || busy}>
            {cal?.status === "denied" ? "Open Privacy Settings" : "Connect calendar"}
          </button>
        )}
      </div>
      {on && (
        <div className="cal-accts">
          {cal.accounts.length > 0 && (
            <ul>
              {cal.accounts.map((a, i) => {
                const glyph = a.kind === "google" ? siGooglecalendar : a.kind === "icloud" ? siIcloud : null;
                const kind = a.kind !== "other" && a.kind !== "local" && !a.title.toLowerCase().includes(ACCOUNT_KIND[a.kind].toLowerCase()) ? ACCOUNT_KIND[a.kind] : null;
                return (
                  <li key={i}>
                    <span className="cal-ic" aria-hidden="true">
                      {glyph
                        ? <svg viewBox="0 0 24 24" width={14} height={14} fill={a.kind === "google" ? `#${glyph.hex}` : "currentColor"}><path d={glyph.path} /></svg>
                        : <Icons.calendar />}
                    </span>
                    <span className="cal-name">{a.title}{kind && <span className="cal-kind"> · {kind}</span>}</span>
                    <span className="cal-n">{a.calendars === 1 ? "1 calendar" : `${a.calendars} calendars`}</span>
                  </li>
                );
              })}
            </ul>
          )}
          <div className="cal-foot">
            <small>{cal.accounts.length === 0 ? `No calendar accounts on ${thisDevice()} yet.` : hasGoogle ? byPlatform("Accounts come from macOS Internet Accounts.", "Accounts come from Windows email & accounts.") : byPlatform("Google Calendar comes in through macOS Internet Accounts.", "Google Calendar comes in through Windows email & accounts.")}</small>
            <button className="btn g sm" type="button" onClick={() => call("calendar.openAccounts")}>
              {hasGoogle ? "Manage accounts…" : "Add Google account…"}
            </button>
          </div>
        </div>
      )}
    </div>
  );
}

/** Apple Notes backup: incremental, duplicate-free backup of every completed meeting. */
function AppleNotesCard() {
  const [st, setSt] = useState<AppleNotesStatus | null>(null);
  const [folderDraft, setFolderDraft] = useState("Resonant Meetings");
  const [actionErr, setActionErr] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  const refresh = useCallback(() => {
    return call("appleNotes.status")
      .then((res) => {
        setSt(res);
        setFolderDraft(res.folderName);
        setActionErr(null);
      })
      .catch((e) => setActionErr(errorText(e)));
  }, []);

  useEffect(() => {
    refresh();
    const unsub = onPush((e) => {
      if (e.name === "appleNotes.changed") {
        setSt(e.payload);
      }
    });
    const onFocus = () => { refresh(); };
    addEventListener("focus", onFocus);
    return () => {
      unsub();
      removeEventListener("focus", onFocus);
    };
  }, [refresh]);

  const configure = async (patch: {
    enabled?: boolean;
    folderName?: string;
    accountName?: string;
    includeTranscript?: boolean;
  }) => {
    setActionErr(null);
    setSt((prev) => (prev ? { ...prev, ...patch } : prev));
    try {
      const next = await call("appleNotes.configure", patch);
      setSt(next);
      setFolderDraft(next.folderName);
    } catch (e) {
      setActionErr(errorText(e));
      refresh();
    }
  };

  const commitFolder = () => {
    const trimmed = folderDraft.trim() || "Resonant Meetings";
    setFolderDraft(trimmed);
    if (st && trimmed !== st.folderName) {
      configure({ folderName: trimmed });
    }
  };

  const syncAll = async () => {
    commitFolder();
    setBusy(true);
    setActionErr(null);
    try {
      const next = await call("appleNotes.syncAll", { force: false });
      setSt(next);
    } catch (e) {
      setActionErr(errorText(e));
    } finally {
      setBusy(false);
    }
  };

  const openFolder = async () => {
    commitFolder();
    setActionErr(null);
    try {
      await call("appleNotes.openFolder");
    } catch (e) {
      setActionErr(errorText(e));
    }
  };

  const pct = st && st.progressTotal > 0 ? Math.min(100, Math.round((st.progressCompleted / st.progressTotal) * 100)) : 0;
  const badgeLabel = !st
    ? "Checking…"
    : st.isSyncing
      ? (st.progressTotal > 0 ? `Syncing ${st.progressCompleted}/${st.progressTotal}` : "Checking…")
      : st.permissionStatus === "denied"
        ? "Permission needed"
        : st.enabled
          ? `${st.syncedCount}/${st.totalCount} backed up`
          : "Off";

  const statusLine = !st
    ? "Checking Apple Notes status…"
    : st.isSyncing
      ? (st.progressTotal > 0
        ? `Backing up ${st.progressCompleted} of ${st.progressTotal} meetings…`
        : "Scanning meetings for changes…")
      : st.lastSummary
        ? st.lastSummary
        : st.totalCount > 0
          ? `${st.syncedCount} of ${st.totalCount} meetings backed up in “${st.folderName}”.`
          : "No completed meetings to back up yet.";

  const shownError = actionErr ?? st?.lastError ?? null;

  return (
    <div className="set-card">
      <div className="notes-head">
        <span className="eyebrow">Apple Notes Backup</span>
        <span className={"set-badge" + (st?.enabled && st.permissionStatus !== "denied" ? " on" : "")}>
          <span className="set-dot" aria-hidden="true" />
          {badgeLabel}
        </span>
      </div>

      <div className="set">
        <div>
          <b>Sync meetings to Apple Notes</b>
          <small>
            Back up finished, edited, and imported meetings to Apple Notes. Updates notes in place without duplicates and never deletes backups.
          </small>
        </div>
        <Switch.Root
          className="sw"
          checked={Boolean(st?.enabled)}
          disabled={!st}
          onCheckedChange={(v) => configure({ enabled: v })}
          aria-label="Sync meetings to Apple Notes"
        >
          <Switch.Thumb className="sw-th" />
        </Switch.Root>
      </div>

      <div className="set">
        <div>
          <b>Notes folder</b>
          <small>Dedicated folder inside Apple Notes for your meeting backups.</small>
        </div>
        <input
          className="set-input"
          type="text"
          aria-label="Apple Notes folder name"
          placeholder="Resonant Meetings"
          disabled={!st}
          value={folderDraft}
          onChange={(e) => setFolderDraft(e.target.value)}
          onBlur={commitFolder}
          onKeyDown={(e) => {
            if (e.key === "Enter") {
              e.currentTarget.blur();
            }
          }}
        />
      </div>

      {st && st.availableAccounts.length > 0 && (
        <div className="set">
          <div>
            <b>Apple Notes account</b>
            <small>Choose which Notes account stores backed-up meetings.</small>
          </div>
          <span className="set-select-wrap">
            <select
              className="set-select"
              aria-label="Apple Notes account"
              value={st.accountName}
              onChange={(e) => configure({ accountName: e.target.value })}
            >
              <option value="">Default Account</option>
              {st.availableAccounts.map((acct) => (
                <option key={acct} value={acct}>{acct}</option>
              ))}
            </select>
            <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
          </span>
        </div>
      )}

      <div className="set">
        <div>
          <b>Include full transcript</b>
          <small>Append the speaker-labeled transcript below notes and action items.</small>
        </div>
        <Switch.Root
          className="sw"
          checked={st?.includeTranscript ?? true}
          disabled={!st}
          onCheckedChange={(v) => configure({ includeTranscript: v })}
          aria-label="Include full transcript in Apple Notes"
        >
          <Switch.Thumb className="sw-th" />
        </Switch.Root>
      </div>

      <div className="set">
        <div>
          <b>Backup status</b>
          <small>{statusLine}</small>
        </div>
        <div className="notes-actions">
          {st?.isSyncing ? (
            <span className="notes-prog">
              {st.progressTotal > 0 && (
                <span className="notes-bar" aria-hidden="true">
                  <span style={{ width: `${pct}%` }} />
                </span>
              )}
              <span className="set-val">
                {st.progressTotal > 0 ? `${st.progressCompleted}/${st.progressTotal}` : "Checking…"}
              </span>
            </span>
          ) : (
            <>
              <button className="btn p sm" type="button" disabled={!st || busy} onClick={syncAll}>
                Sync now
              </button>
              <button className="btn s sm" type="button" disabled={!st || busy} onClick={openFolder}>
                <Icons.note />
                Open in Notes
              </button>
            </>
          )}
        </div>
      </div>

      {st?.permissionStatus === "denied" && (
        <div className="notes-warn" role="alert">
          <span>Allow Resonant to control Apple Notes in System Settings › Privacy &amp; Security › Automation.</span>
          <button className="btn s sm" type="button" onClick={() => call("appleNotes.openPrivacy")}>
            Open Privacy Settings
          </button>
        </div>
      )}

      {shownError && st?.permissionStatus !== "denied" && (
        <div className="notes-warn" role="alert">
          <span>{shownError}</span>
        </div>
      )}
    </div>
  );
}

/** Lifetime of a pairing code; matches `LocalMeetingSyncManager.startPairingSession(ttl: 300)`. */
const LOCAL_SYNC_PAIRING_TTL_SECONDS = 300;

/** 100% offline, zero-cloud Wi-Fi & AWDL peer-to-peer meeting sync with Resonant iPhone companion app. */
function LocalSyncCard() {
  const [st, setSt] = useState<LocalSyncStatus | null>(null);
  const [busy, setBusy] = useState(false);
  const [actionErr, setActionErr] = useState<string | null>(null);
  const [copiedCode, setCopiedCode] = useState(false);
  const [nowMs, setNowMs] = useState(() => Date.now());

  useEffect(() => {
    let alive = true;
    void call("localSync.status")
      .then((next) => {
        if (alive) setSt(next);
      })
      .catch((e) => {
        if (alive) setActionErr(errorText(e));
      });
    const off = onPush((ev) => {
      if (ev.name === "localSync.changed" && alive) {
        setSt(ev.payload);
      }
    });
    return () => {
      alive = false;
      off();
    };
  }, []);

  useEffect(() => {
    if (!st?.activePairing) return;
    setNowMs(Date.now());
    const id = window.setInterval(() => setNowMs(Date.now()), 1000);
    return () => window.clearInterval(id);
  }, [st?.activePairing?.expiresAt]);

  const setEnabled = async (enabled: boolean) => {
    setBusy(true);
    setActionErr(null);
    try {
      const next = await call("localSync.setEnabled", { enabled });
      setSt(next);
    } catch (e) {
      setActionErr(errorText(e));
    } finally {
      setBusy(false);
    }
  };

  const startPairing = async () => {
    setBusy(true);
    setActionErr(null);
    setCopiedCode(false);
    try {
      const next = await call("localSync.startPairing");
      setSt(next);
    } catch (e) {
      setActionErr(errorText(e));
    } finally {
      setBusy(false);
    }
  };

  const cancelPairing = async () => {
    setBusy(true);
    setActionErr(null);
    try {
      const next = await call("localSync.cancelPairing");
      setSt(next);
    } catch (e) {
      setActionErr(errorText(e));
    } finally {
      setBusy(false);
    }
  };

  const unpairDevice = async (deviceId: string) => {
    setBusy(true);
    setActionErr(null);
    try {
      const next = await call("localSync.unpairDevice", { deviceId });
      setSt(next);
    } catch (e) {
      setActionErr(errorText(e));
    } finally {
      setBusy(false);
    }
  };

  const copyPairingCode = async (payloadUri: string) => {
    try {
      const res = await call("clipboard.write", { text: payloadUri });
      if (!res?.ok) {
        setActionErr("Could not copy pairing code to clipboard. Select and copy the code below manually.");
        return;
      }
      setActionErr(null);
      setCopiedCode(true);
      window.setTimeout(() => setCopiedCode(false), 2000);
    } catch (e) {
      setActionErr(errorText(e));
    }
  };

  const formatTimestamp = (iso?: string | null): string => {
    if (!iso) return "Never synced";
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return "Never synced";
    return d.toLocaleString([], { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });
  };

  const remainingSeconds = st?.activePairing
    ? Math.max(0, Math.ceil((new Date(st.activePairing.expiresAt).getTime() - nowMs) / 1000))
    : 0;
  const countdownLabel = `${Math.floor(remainingSeconds / 60)}:${String(remainingSeconds % 60).padStart(2, "0")}`;
  const pairingExpired = Boolean(st?.activePairing) && remainingSeconds <= 0;
  // Codes live for five minutes (LocalMeetingSyncManager.startPairingSession ttl: 300).
  const remainingFraction = Math.min(1, remainingSeconds / LOCAL_SYNC_PAIRING_TTL_SECONDS);

  const badgeLabel = !st
    ? "Checking…"
    : !st.enabled
      ? "Off"
      : st.isTranscribingMobileAudio
        ? "Transcribing"
        : st.activePairing && !pairingExpired
          ? "Pairing"
          : st.isRunning
            ? (st.pairedDevices.length > 0 ? `${st.pairedDevices.length} paired` : "Ready")
            : "Starting…";

  const statusLine = !st
    ? "Checking the local sync service…"
    : !st.enabled
      ? "Turn on to sync with Resonant on iPhone over Wi-Fi and AWDL."
      : st.isTranscribingMobileAudio
        ? `Transcribing an iPhone recording on this Mac${st.pendingTranscriptions > 1 ? ` (${st.pendingTranscriptions} queued)` : ""}…`
        : st.lastSummary
          ? `${st.lastSummary}${st.lastSyncedAt ? ` · ${formatTimestamp(st.lastSyncedAt)}` : ""}`
          : st.lastSyncedAt
            ? `Last synced ${formatTimestamp(st.lastSyncedAt)}.`
            : st.isRunning
              ? "Listening on this network. No account or cloud involved."
              : "Starting the local sync listener…";

  const shownError = actionErr ?? st?.lastError ?? null;

  return (
    <div className="set-card">
      <div className="notes-head">
        <span className="eyebrow">iPhone Sync (Offline)</span>
        <span className={"set-badge" + (st?.enabled && st.isRunning ? " on" : "")}>
          <span className="set-dot" aria-hidden="true" />
          {badgeLabel}
        </span>
      </div>

      <div className="set">
        <div>
          <b>Sync meetings with iPhone</b>
          <small>
            Peer-to-peer over Wi-Fi and AWDL, end-to-end encrypted. Recordings made on iPhone are transcribed on this Mac and sent back.
          </small>
        </div>
        <Switch.Root
          className="sw"
          checked={Boolean(st?.enabled)}
          disabled={!st || busy}
          onCheckedChange={(v) => void setEnabled(v)}
          aria-label="Sync meetings with iPhone"
        >
          <Switch.Thumb className="sw-th" />
        </Switch.Root>
      </div>

      <div className="set">
        <div>
          <b>{st?.pairedDevices.length ? "Pair another iPhone" : "Pair an iPhone"}</b>
          <small>{statusLine}</small>
        </div>
        <div className="notes-actions">
          {st?.activePairing ? (
            <button className="btn s sm" type="button" disabled={busy} onClick={() => void cancelPairing()}>
              Cancel
            </button>
          ) : (
            <button className="btn p sm" type="button" disabled={!st || !st.enabled || busy} onClick={() => void startPairing()}>
              Pair iPhone
            </button>
          )}
        </div>
      </div>

      {st?.activePairing && (
        <div className={"lsync-pair" + (pairingExpired ? " expired" : "")}>
          <div className="lsync-qr" aria-live="polite">
            {st.activePairing.qrDataUrl ? (
              <img src={st.activePairing.qrDataUrl} alt="QR code to pair Resonant on iPhone" />
            ) : (
              <span className="lsync-qr-empty">Use the pairing link</span>
            )}
            {pairingExpired && (
              <div className="lsync-qr-veil">
                <span>Code expired</span>
                <button className="btn p sm" type="button" disabled={busy} onClick={() => void startPairing()}>
                  New code
                </button>
              </div>
            )}
          </div>

          <div className="lsync-pair-info">
            <div className="lsync-pair-head">
              <b>Scan with Resonant on iPhone</b>
              <span className={"lsync-countdown" + (remainingSeconds > 0 && remainingSeconds <= 30 ? " low" : "")}>
                {pairingExpired ? "Expired" : countdownLabel}
              </span>
            </div>
            <div
              className="lsync-timer"
              role="progressbar"
              aria-label="Time left on this pairing code"
              aria-valuemin={0}
              aria-valuemax={LOCAL_SYNC_PAIRING_TTL_SECONDS}
              aria-valuenow={remainingSeconds}
            >
              <span style={{ transform: `scaleX(${remainingFraction})` }} />
            </div>
            <ol className="lsync-steps">
              <li>Open Resonant on iPhone and go to <b>Sync</b>.</li>
              <li>Tap <b>Pair with Mac</b> and point the camera at this code.</li>
            </ol>
            <div className="lsync-code">
              <code>{st.activePairing.payloadUri}</code>
              <button
                className="btn g icon"
                type="button"
                aria-label={copiedCode ? "Copied" : "Copy pairing link"}
                data-tip={copiedCode ? "Copied" : "Copy pairing link"}
                onClick={() => void copyPairingCode(st.activePairing!.payloadUri)}
              >
                {copiedCode ? <Icons.check /> : <Icons.copy />}
              </button>
            </div>
            <small className="lsync-hint">No camera, or using Simulator? Paste this link under “Can’t scan?” on iPhone.</small>
          </div>
        </div>
      )}

      {st && st.pairedDevices.length > 0 && (
        <div className="wr-subblock">
          <span className="eyebrow">Paired iPhones</span>
          <ul className="lsync-devices">
            {st.pairedDevices.map((dev) => (
              <li className="lsync-dev-row" key={dev.deviceId}>
                <span className="lsync-dev-ic" aria-hidden="true"><Icons.phone /></span>
                <div className="lsync-dev-main">
                  <b>{dev.deviceName}</b>
                  <small>
                    {dev.lastSyncedAt ? `Synced ${formatTimestamp(dev.lastSyncedAt)}` : "Not synced yet"} · paired {formatTimestamp(dev.pairedAt)}
                  </small>
                </div>
                <button
                  className="btn g sm"
                  type="button"
                  disabled={busy}
                  onClick={() => void unpairDevice(dev.deviceId)}
                >
                  Unpair
                </button>
              </li>
            ))}
          </ul>
        </div>
      )}

      {shownError && (
        <div className="notes-warn" role="alert">
          <span>{shownError}</span>
        </div>
      )}
    </div>
  );
}

function SelfEmailsEditor({
  emails,
  detected,
  disabled,
  onChange,
}: {
  emails: string[];
  detected: string[];
  disabled: boolean;
  onChange: (next: string[]) => void;
}) {
  const [draft, setDraft] = useState("");
  const inputRef = useRef<HTMLInputElement>(null);
  const detectedSet = new Set(detected.map((e) => e.toLowerCase()));

  const add = (raw: string) => {
    const clean = raw.trim().toLowerCase();
    if (!clean || !clean.includes("@")) return;
    if (!emails.some((e) => e.toLowerCase() === clean)) {
      onChange([...emails, clean]);
    }
    setDraft("");
  };

  return (
    <div style={{ flex: "1 1 260px", maxWidth: 340 }}>
      <div className="tag-box" onClick={() => inputRef.current?.focus()}>
        {emails.map((email) => (
          <span key={email} className="tag-chip" title={detectedSet.has(email.toLowerCase()) ? "Auto-detected" : "Added manually"}>
            <span>{email}</span>
            <button
              type="button"
              disabled={disabled}
              aria-label={`Remove ${email}`}
              onClick={() => onChange(emails.filter((e) => e !== email))}
            >
              <Icons.x />
            </button>
          </span>
        ))}
        <input
          ref={inputRef}
          disabled={disabled}
          value={draft}
          placeholder={emails.length ? "Add email…" : "you@company.com"}
          aria-label="Add your email address"
          onChange={(e) => {
            const v = e.target.value;
            if (v.endsWith(",") || v.endsWith(" ")) add(v.slice(0, -1));
            else setDraft(v);
          }}
          onBlur={() => { if (draft.trim()) add(draft); }}
          onKeyDown={(e) => {
            if (e.key === "Enter") {
              e.preventDefault();
              add(draft);
            }
            if (e.key === "Backspace" && !draft && emails.length) {
              onChange(emails.slice(0, -1));
            }
          }}
        />
      </div>
    </div>
  );
}

function parseCustomTemplateSections(rawPrompt: string, fallbackTitle: string): MeetingTemplateSectionDTO[] {
  const trimmed = rawPrompt.trim();
  if (!trimmed) {
    return [{
      id: "custom-main",
      title: fallbackTitle,
      guidance: "Summarize key points, decisions, and next steps.",
      kind: "custom",
    }];
  }
  const chunks = trimmed.includes("\n")
    ? trimmed.split(/\r?\n+/)
    : trimmed.split(/\s*,\s*/);
  const inferKind = (title: string): string => {
    const low = title.toLowerCase();
    if (low.includes("decision")) return "decisions";
    if (low.includes("action") || low.includes("next step") || low.includes("todo")) return "action_items";
    if (low.includes("question") || low.includes("open")) return "questions";
    if (low.includes("blocker") || low.includes("risk")) return "blockers";
    if (low.includes("overview") || low.includes("summary")) return "overview";
    if (low.includes("topic")) return "topics";
    return "custom";
  };
  const sections: MeetingTemplateSectionDTO[] = chunks
    .map((line) => line.replace(/^[-*\d.)\s]+/, "").trim())
    .filter(Boolean)
    .map((line, i) => {
      const colon = line.indexOf(":");
      const title = (colon > 0 ? line.slice(0, colon) : line).trim() || `Section ${i + 1}`;
      const guidance = (colon > 0 ? line.slice(colon + 1) : line).trim() || title;
      return {
        id: `custom-${i + 1}`,
        title,
        guidance,
        kind: inferKind(title),
      };
    });
  return sections.length > 0 ? sections : [{
    id: "custom-main",
    title: fallbackTitle,
    guidance: "Summarize key points, decisions, and next steps.",
    kind: "custom",
  }];
}
