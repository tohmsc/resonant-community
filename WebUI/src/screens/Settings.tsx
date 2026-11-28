import { useCallback, useEffect, useRef, useState } from "react";
import { Switch } from "@base-ui/react/switch";
import { call, type CalendarState, type FullSettings, type LegacyTab } from "../bridge";
import { Icons } from "../components/Icons";
import { siGooglecalendar, siIcloud } from "simple-icons";
import { DictationModelsCard, MeetingModelsCards } from "./SettingsModels";
import "../screens.css";

export type SettingsPage = "general" | "dictation" | "memos" | "meetings" | "ai" | "vocabulary" | "mcp" | "account" | "diagnostics";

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
export const SETTINGS_PAGES: { id: SettingsPage; label: string; title: string; sub?: string; icon: () => React.ReactNode }[] = [
  { id: "general", label: "General", title: "General", sub: "How Resonant opens and updates.", icon: () => <Icons.gear /> },
  { id: "dictation", label: "Dictation", title: "Dictation", sub: "Your trigger key, shortcuts, microphone, language and speech model.", icon: () => <Icons.dictation /> },
  { id: "memos", label: "Memos", title: "Memos", sub: "Quick voice notes from any app.", icon: () => <Icons.memo /> },
  { id: "meetings", label: "Meetings", title: "Meetings", sub: "Calendar, detection, models, audio and notes.", icon: () => <Icons.meeting /> },
  { id: "ai", label: "AI & Processing", title: "AI & Processing", icon: () => <Icons.cpu /> },
  { id: "vocabulary", label: "Vocabulary", title: "Vocabulary", icon: () => <Icons.words /> },
  { id: "mcp", label: "AI apps (MCP)", title: "AI apps", icon: () => <Icons.mcpLogo /> },
  { id: "account", label: "Backup & Support", title: "Backup & Support", sub: "Your local vault, backups, and a line to us.", icon: () => <Icons.download /> },
  { id: "diagnostics", label: "Diagnostics", title: "Diagnostics", sub: "A report to attach when something goes wrong.", icon: () => <Icons.pulse /> },
];

export const isSettingsPage = (v: string | null): v is SettingsPage => SETTINGS_PAGES.some((p) => p.id === v);

/** One Settings page (General, Dictation, Memos, Meetings, Backup & Support,
 *  Diagnostics) as a single centred column. Pages are picked in the sidebar. */
export function SettingsScreen({
  page,
  onBack,
  onOpenImport,
}: {
  page: Exclude<SettingsPage, "ai" | "vocabulary" | "mcp">;
  /** Only when the sidebar is hidden, so there's still a visible way out. */
  onBack?: () => void;
  onOpenImport: () => void;
}) {
  const [s, setS] = useState<FullSettings | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [diagSent, setDiagSent] = useState(false);
  const diagTimer = useRef<number | null>(null);
  const updateSeq = useRef(0);

  useEffect(() => {
    return () => {
      if (diagTimer.current !== null) window.clearTimeout(diagTimer.current);
    };
  }, []);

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

  const update = useCallback(
    async (patch: Partial<Record<string, boolean | string | null>>) => {
      const seq = ++updateSeq.current;
      setError(null);
      // Flip the control now. The reply can arrive late (Open at login waits on
      // macOS), so it never moves a control the user just set back to its old value.
      setS((prev) => (prev ? ({ ...prev, ...patch } as FullSettings) : prev));
      try {
        const next = await call("settings.update", { patch });
        if (seq === updateSeq.current) setS({ ...next, ...patch } as FullSettings);
      } catch (e) {
        if (seq === updateSeq.current) {
          setError(errorText(e));
          load();
        }
      }
    },
    [load],
  );

  const openLegacy = (tab: LegacyTab) => call("app.openLegacy", { tab });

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
  // Older app builds send no options: offer the current key alone so the row still reads.
  const triggerOptions = s?.hotkeyTriggerOptions?.length
    ? s.hotkeyTriggerOptions
    : s ? [{ id: s.hotkeyTrigger, label: triggerLabel }] : [];
  const triggerInOptions = Boolean(s && triggerOptions.some((o) => o.id === s.hotkeyTrigger));
  const isHoldMode = (s?.hotkeyMode ?? "hold") === "hold";
  const triggerKeyName = s?.hotkeyTrigger === "fn" ? "fn" : triggerLabel;
  const topIndicatorLabel =
    s?.hasHardwareNotch === true
      ? "In the notch"
      : s?.hasHardwareNotch === false
        ? "At the top of the screen"
        : "At the top";
  const dictationShortcuts: { id: string; label: string; prefix?: string; keys: string[] }[] = [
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
    { id: "memo", label: "Memo", keys: [triggerKeyName, "⌃ Control"] },
    ...(s?.hotkeyHoldLockEnabled !== false
      ? [{ id: "memo-lock", label: "Hands-free memo", keys: [triggerKeyName, "⌃ Control", "Space"] }]
      : []),
    ...(s?.commandShortcutEnabled === true
      ? [{ id: "command", label: "Command", keys: ["fn", "⇧ Shift"] }]
      : []),
  ];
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

  const meta = SETTINGS_PAGES.find((p) => p.id === page)!;

  return (
    <section className="col set-page">
      <SettingsHead title={meta.title} sub={meta.sub} onBack={onBack} />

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
              <span className="eyebrow">Application</span>
              {renderToggle("showInDock", "Show in Dock", "Off keeps Resonant in the menu bar only.")}
              {renderToggle("launchAtLogin", "Open at login", "Ready the moment you press your trigger key.")}
              {renderToggle("betaUpdates", "Beta updates", "Get new builds first, with small delta downloads.")}
            </div>
          </>
        )}

        {page === "diagnostics" && (
          <div className="set-card">
            <span className="eyebrow">Diagnostic report</span>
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
                  <li>App, macOS and Mac model</li>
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
          </div>
        )}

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
                    {s && !triggerInOptions && <option value={s.hotkeyTrigger}>{triggerLabel}</option>}
                    {triggerOptions.map((o) => (
                      <option key={o.id} value={o.id}>{o.label}</option>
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

              {renderToggle(
                "hotkeyHoldLockEnabled",
                isHoldMode ? "Spacebar hands-free lock" : "Spacebar hands-free memo lock",
                isHoldMode
                  ? `While holding to talk, tap Space to keep recording after releasing ${triggerKeyName}.`
                  : `While holding ${triggerKeyName} + Control for a memo, tap Space to keep recording after releasing.`,
              )}
              {isHoldMode &&
                renderToggle(
                  "hotkeyDoubleTapLockEnabled",
                  `Double-tap ${triggerKeyName} for hands-free`,
                  `Tap ${triggerKeyName} twice to start dictating without holding. Tap ${triggerKeyName} again to stop.`,
                )}
              <div className="set">
                <div>
                  <b>Show dictation</b>
                  <small>Meetings stay at the top of the screen.</small>
                </div>
                <div className="set-seg" role="group" aria-label="Show dictation">
                  <button
                    type="button"
                    className="set-seg-btn"
                    aria-pressed={!(s?.dictationAtBottom ?? false)}
                    disabled={!s}
                    onClick={() => update({ dictationAtBottom: false })}
                  >
                    {topIndicatorLabel}
                  </button>
                  <button
                    type="button"
                    className="set-seg-btn"
                    aria-pressed={Boolean(s?.dictationAtBottom)}
                    disabled={!s}
                    onClick={() => update({ dictationAtBottom: true })}
                  >
                    At the bottom of the screen
                  </button>
                </div>
              </div>
              {renderToggle(
                "liveTranscriptPreviewEnabled",
                "Live transcript preview",
                "Show words as you speak before pasting into the target app.",
              )}
            </div>

            <div className="set-card">
              <span className="eyebrow">Shortcuts</span>
              <div className="kbd-grid compact">
                {dictationShortcuts.map((item) => (
                  <div className="kbd-row" key={item.id}>
                    <div className="kbd-row-text">
                      <b>{item.label}</b>
                    </div>
                    <span className="kbd-keys">
                      {item.prefix && <span className="kbd-prefix">{item.prefix}</span>}
                      {item.keys.map((key, idx) => (
                        <span key={`${item.id}-${idx}`} style={{ display: "inline-flex", alignItems: "center", gap: 5 }}>
                          {idx > 0 && <span className="kbd-plus">+</span>}
                          <span className="kbd-cap">{key}</span>
                        </span>
                      ))}
                    </span>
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

            <DictationModelsCard />
          </>
        )}

        {page === "memos" && (
          <>
            <div className="set-card">
              <span className="eyebrow">Shortcuts</span>
              <p className="set-card-desc">
                Capture quick voice notes from any app without pasting into your cursor.
              </p>
              <div className="kbd-grid">
                <div className="kbd-row">
                  <div className="kbd-row-text">
                    <b>Hold &amp; record a memo</b>
                    <small>Bottom-left two keys on Mac QWERTY ({triggerLabel} + Control).</small>
                  </div>
                  <span className="kbd-keys" aria-label="Trigger plus Control">
                    <span className="kbd-cap">Trigger</span>
                    <span className="kbd-plus">+</span>
                    <span className="kbd-cap">⌃ Control</span>
                  </span>
                </div>

                {(s?.hotkeyHoldLockEnabled !== false) && (
                  <div className="kbd-row">
                    <div className="kbd-row-text">
                      <b>Lock hands-free recording</b>
                      <small>Tap Space while holding to keep recording after you let go.</small>
                    </div>
                    <span className="kbd-keys" aria-label="Trigger plus Control plus Space">
                      <span className="kbd-cap">Trigger</span>
                      <span className="kbd-plus">+</span>
                      <span className="kbd-cap">⌃ Control</span>
                      <span className="kbd-plus">+</span>
                      <span className="kbd-cap">Space</span>
                    </span>
                  </div>
                )}
              </div>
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

            <MeetingModelsCards />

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
                "meetingSaveAudio",
                "Save meeting audio",
                "Store local meeting recordings on this Mac for playback and re-transcription.",
              )}

              <div className="set">
                <div>
                  <b>Default note template</b>
                  <small>Structure used when summarizing finished meetings.</small>
                </div>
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
              </div>
            </div>

            <div className="set-card">
              <span className="eyebrow">Advanced</span>
              <div className="set">
                <div>
                  <b>Classic Meeting Settings</b>
                  <small>Post-meeting webhooks and additional calendar preferences.</small>
                </div>
                <button className="btn s sm" type="button" onClick={() => openLegacy("meetings")}>
                  Open…
                </button>
              </div>
            </div>
          </>
        )}

        {page === "account" && (
          <LocalBackupAndSupportSection
            onOpenImport={onOpenImport}
            onOpenLegacy={() => openLegacy("settings")}
          />
        )}
      </div>
    </section>
  );
}

/** The header every Settings page shares: eyebrow, page title, one line. */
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
        <span className="eyebrow">Settings</span>
        <h1>{title}{count && <> <span>{count}</span></>}</h1>
        {sub && <p className="scr-sub">{sub}</p>}
      </div>
    </div>
  );
}

const ACCOUNT_KIND: Record<CalendarState["accounts"][number]["kind"], string> = {
  google: "Google", icloud: "iCloud", exchange: "Exchange", local: "On this Mac", other: "Calendar",
};

type ScopedNotice = { kind: "ok" | "err"; text: string } | null;

function LocalBackupAndSupportSection({
  onOpenImport,
  onOpenLegacy,
}: {
  onOpenImport: () => void;
  onOpenLegacy: () => void;
}) {
  const [busy, setBusy] = useState<string | null>(null);
  const [backupNotice, setBackupNotice] = useState<ScopedNotice>(null);
  const [supportNotice, setSupportNotice] = useState<ScopedNotice>(null);
  const [supportMsg, setSupportMsg] = useState("");
  const [supportEmail, setSupportEmail] = useState("");
  const [supportKind, setSupportKind] = useState<"bug" | "feature" | "support">("bug");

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
    <>
      <div className="set-card">
        <span className="eyebrow">Local vault &amp; backup</span>

        <div className="set">
          <div>
            <b>Local vault</b>
            <small>Free, offline, and open source. Your recordings, transcripts, and dictionary stay on this Mac.</small>
          </div>
          <button
            className="btn s sm"
            type="button"
            disabled={busy !== null}
            onClick={() => void call("vault.reveal")}
          >
            Reveal in Finder
          </button>
        </div>

        <div className="set">
          <div>
            <b>Settings &amp; dictionary backup</b>
            <small>Export a .resonantbackup file to back up or move to a new Mac — 100% offline, no account needed.</small>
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

      <div className="set-card">
        <span className="eyebrow">Support</span>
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

      <div className="set-card">
        <span className="eyebrow">Data &amp; Preferences</span>
        <div className="set">
          <div>
            <b>Import from…</b>
            <small>Bring in dictation and meeting history from other apps.</small>
          </div>
          <button className="btn s sm" type="button" onClick={onOpenImport}>
            <Icons.download />
            Import…
          </button>
        </div>

        <div className="set">
          <div>
            <b>Classic Preferences</b>
            <small>Writing rules, paste delivery, and privacy preferences.</small>
          </div>
          <button className="btn s sm" type="button" onClick={onOpenLegacy}>
            Open…
          </button>
        </div>
      </div>
    </>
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
            <small>{cal.accounts.length === 0 ? "No calendar accounts on this Mac yet." : hasGoogle ? "Accounts come from macOS Internet Accounts." : "Google Calendar comes in through macOS Internet Accounts."}</small>
            <button className="btn g sm" type="button" onClick={() => call("calendar.openAccounts")}>
              {hasGoogle ? "Manage accounts…" : "Add Google account…"}
            </button>
          </div>
        </div>
      )}
    </div>
  );
}
