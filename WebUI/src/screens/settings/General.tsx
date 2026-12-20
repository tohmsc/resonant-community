import { useCallback, useEffect, useRef, useState } from "react";
import { Switch } from "@base-ui/react/switch";
import { call, onPush, type AppUpdateState, type PasteDiagnosticReport } from "../../bridge";
import { GlyphTile } from "../../components/AppLogo";
import { BRANDS } from "../../brands";
import { Icons } from "../../components/Icons";
import { SettingsAdvanced, SettingsHead, SettingsRow, SettingsSection } from "../../components/SettingsLayout";
import { byPlatform, deviceName, isWindowsPlatform } from "../../platform";
import type { SettingsPage, SettingsView } from "../../settingsNav";
import { isSurfaceVisible, useSurfaceVisible } from "../../visibility";
import { LabsSection } from "../Labs";
import { MicCheck, PasteResult, SettingsError, ToggleRow, micStatusOk } from "./shared";
import { errorText, useFullSettings } from "./useFullSettings";

const DISCORD = BRANDS.find((b) => b.id === "discord")!;
const MIC_CHECK_MS = 2500;

type ScopedNotice = { kind: "ok" | "err"; text: string } | null;

/** Settings › General. On the page: updates, startup, Dock, sounds, Help,
 *  Check my setup, and backups. Advanced holds beta builds, volume, sidebar
 *  shortcuts, the welcome guide, the diagnostic report and Labs. */
export function GeneralSettings({
  onBack,
  onOpenImport,
  onNavigate,
}: {
  onBack?: () => void;
  onOpenImport: () => void;
  onNavigate: (page: SettingsPage | SettingsView, anchor?: string | null) => void;
}) {
  const { s, error, setError, load, update } = useFullSettings();
  const [updateState, setUpdateState] = useState<AppUpdateState | null>(null);
  const [checkingUpdate, setCheckingUpdate] = useState(false);
  const [contactOpen, setContactOpen] = useState(false);
  const [diagSent, setDiagSent] = useState(false);
  const diagTimer = useRef<number | null>(null);

  useEffect(() => {
    call("app.updateState").then(setUpdateState).catch(() => undefined);
    const off = onPush((e) => { if (e.name === "update.changed") setUpdateState(e.payload); });
    return () => {
      off();
      if (diagTimer.current !== null) window.clearTimeout(diagTimer.current);
    };
  }, []);

  const exportDiagnostics = async () => {
    setError(null);
    try {
      if (!(await call("app.exportDiagnostics")).ok) return;
      setDiagSent(true);
      if (diagTimer.current !== null) window.clearTimeout(diagTimer.current);
      diagTimer.current = window.setTimeout(() => setDiagSent(false), 2000);
    } catch (e) {
      setError(errorText(e));
    }
  };

  const updateTitle = updateState?.title ?? (updateState?.available ? `Update available${updateState.displayVersion ? ` (${updateState.displayVersion})` : ""}` : "Up to date");
  const updateSub = updateState?.subtitle ?? (updateState?.version ? `Version ${updateState.version}` : "Resonant checks for new releases on its own.");

  return (
    <section className="col set-page">
      <SettingsHead title="General" sub="Updates, startup, sounds, help and backups." onBack={onBack} />
      <SettingsError error={error} onRetry={() => void load()} />

      <div className="set-body">
        <SettingsSection title="App" description="How Resonant starts, updates and sounds.">
          <SettingsRow id="sec-updates" title={updateTitle} description={updateSub}>
            <span className="wr-link-acts">
              {updateState?.canRelaunch && (
                <button className="btn p sm" type="button" onClick={() => void call("app.relaunchForUpdate")}>Restart to update</button>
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
                {checkingUpdate ? "Checking…" : "Check"}
              </button>
            </span>
          </SettingsRow>
          <ToggleRow s={s} k="launchAtLogin" update={update} title="Open at login" description="Ready the moment you press your trigger key." />
          <ToggleRow
            s={s}
            k="showInDock"
            update={update}
            title={byPlatform("Show in Dock", "Show in taskbar")}
            description={byPlatform("Off keeps Resonant in the menu bar only.", "Off keeps Resonant in the system tray only.")}
          />
          <ToggleRow
            s={s}
            k="soundsEnabled"
            update={update}
            title="Feedback sounds"
            description="A quiet chime when recording starts, stops, and pastes."
          />
        </SettingsSection>

        <SettingsSection id="sec-help" title="Help" description="Questions, bugs and ideas. A person reads every message.">
          <SettingsRow title="Contact support" description="Report a bug, ask a question or suggest a feature.">
            <button className="btn s sm" type="button" aria-expanded={contactOpen} onClick={() => setContactOpen((o) => !o)}>
              {contactOpen ? "Close" : "Write to us…"}
            </button>
          </SettingsRow>
          {contactOpen && <SupportRequestForm />}
          <div className="set">
            <div className="set-lead">
              <GlyphTile brand={DISCORD} size={28} />
              <div>
                <b>Community</b>
                <small>Ask questions, share how you use Resonant, and hear about new builds first.</small>
              </div>
            </div>
            <button className="btn s sm" type="button" onClick={() => void call("app.openCommunity")}>
              Join Discord
              <Icons.external />
            </button>
          </div>
        </SettingsSection>

        <CheckMySetup onError={(m) => setError(m)} />

        <BackupCard onOpenImport={onOpenImport} />

        <SettingsAdvanced>
          <SettingsSection title="Beta updates">
            <ToggleRow s={s} k="betaUpdates" update={update} title="Beta updates" description="Get new builds first, with small delta downloads." />
          </SettingsSection>

          {s?.soundsEnabled && <SettingsSection title="Sound volume">
            <SettingsRow title="Sound volume" description="Volume for start, stop, and paste chimes.">
              <div className="set-slider-wrap">
                <input
                  className="set-slider"
                  type="range"
                  min={0}
                  max={1}
                  step={0.05}
                  aria-label="Sound volume"
                  disabled={!s}
                  value={s?.soundsVolume ?? 0.5}
                  onChange={(e) => void update({ soundsVolume: Number(e.target.value) })}
                />
                <span className="set-slider-val">{Math.round((s?.soundsVolume ?? 0.5) * 100)}%</span>
              </div>
            </SettingsRow>
          </SettingsSection>}

          <SettingsSection id="sec-sidebar" title="Sidebar shortcuts" description="Which shortcuts show in your sidebar. Home is always there.">
            {(
              [
                ["dictation", "Dictations", "Quick view of your recent dictations."],
                ["command", "Commands", "Voice commands routed to AI coding tools."],
                ["meeting", "Meetings", "Recorded calls and calendar events."],
                ["memo", "Memos", "Short voice memos recorded hands-free."],
              ] as const
            ).map(([key, label, hint]) => {
              const hiddenList = s?.sidebarHiddenShortcuts ?? [];
              const visible = !hiddenList.includes(key);
              return (
                <SettingsRow key={key} title={label} description={hint}>
                  <Switch.Root
                    className="sw"
                    aria-label={label}
                    checked={visible}
                    disabled={!s}
                    onCheckedChange={(checked) => {
                      void update({ sidebarHiddenShortcuts: checked ? hiddenList.filter((x) => x !== key) : [...new Set([...hiddenList, key])] });
                    }}
                  >
                    <Switch.Thumb className="sw-th" />
                  </Switch.Root>
                </SettingsRow>
              );
            })}
          </SettingsSection>

          <SettingsSection title="Welcome guide">
            <SettingsRow title="Replay the welcome guide" description="Permissions, trigger key setup and a voice test.">
              <button className="btn s sm" type="button" onClick={() => void call("onboarding.reopen", { step: "welcome" })}>Replay…</button>
            </SettingsRow>
          </SettingsSection>

          <SettingsSection
            id="sec-diagnostic-report"
            title="Diagnostic report"
            description="Attached automatically when you contact support, or export a local copy here."
          >
            <SettingsRow title="Export diagnostic report" description="A text file to attach to a support request. You choose where it’s saved; nothing is sent.">
              <button className="btn s sm" type="button" onClick={() => void exportDiagnostics()}>
                {diagSent ? <><Icons.check />Exported</> : "Export…"}
              </button>
            </SettingsRow>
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
          </SettingsSection>

          <LabsSection s={s} onUpdate={update} onNavigate={onNavigate} />
        </SettingsAdvanced>
      </div>
    </section>
  );
}

/** One button that checks the microphone and auto-paste together. */
function CheckMySetup({ onError }: { onError: (message: string) => void }) {
  const surfaceVisible = useSurfaceVisible();
  const [phase, setPhase] = useState<"idle" | "mic" | "paste" | "done" | "stopped">("idle");
  const [level, setLevel] = useState<{ level: number; status: string } | null>(null);
  const [mic, setMic] = useState<{ level: number; status: string } | null>(null);
  const [paste, setPaste] = useState<PasteDiagnosticReport | null>(null);
  const peak = useRef<{ level: number; status: string } | null>(null);
  const micOpen = useRef(false);
  const timer = useRef<number | null>(null);
  const alive = useRef(true);
  const runId = useRef(0);
  const isCurrent = (id: number) => alive.current && runId.current === id;
  const stopMic = useCallback((force = false) => {
    window.clearTimeout(timer.current ?? undefined);
    timer.current = null;
    if (micOpen.current || force) call("mic.testStop").catch(() => undefined);
    micOpen.current = false;
  }, []);
  // Windows only: minimizing stops the native mic monitor, so cancel (and say so) rather than report no signal.
  const cancelForHide = useCallback(() => {
    runId.current += 1; stopMic(true); peak.current = null;
    if (alive.current) { setLevel(null); setPhase("stopped"); }
  }, [stopMic]);

  useEffect(() => {
    alive.current = true;
    const off = onPush((e) => {
      if (e.name !== "mic.testLevel" || !micOpen.current) return;
      setLevel(e.payload);
      const best = peak.current;
      // Keep the loudest reading, and any reading that says the mic works.
      if (!best || e.payload.level > best.level || (micStatusOk(e.payload.status) && !micStatusOk(best.status))) peak.current = e.payload;
    });
    return () => { alive.current = false; runId.current += 1; off(); stopMic(); };
  }, [stopMic]);

  useEffect(() => { if (isWindowsPlatform() && !surfaceVisible && micOpen.current) cancelForHide(); }, [surfaceVisible, cancelForHide]);

  const runPaste = async (id: number) => {
    setPhase("paste");
    const report = await call("diagnostics.pasteTest", {}).catch((e: unknown) => { if (isCurrent(id)) onError(errorText(e)); return null; });
    if (isCurrent(id)) { if (report) setPaste(report); setPhase("done"); }
  };

  const run = async () => {
    const id = ++runId.current;
    stopMic();
    setMic(null); setPaste(null); setLevel(null); peak.current = null; setPhase("mic");
    let failure: unknown = null;
    micOpen.current = true;
    try { await call("mic.testStart"); } catch (e) { failure = e ?? "error"; }
    if (!isCurrent(id)) return;
    if (isWindowsPlatform() && !isSurfaceVisible()) { cancelForHide(); return; }
    if (failure !== null) {
      micOpen.current = false; setMic({ level: 0, status: "unavailable" });
      onError(errorText(failure));
      return runPaste(id);
    }
    timer.current = window.setTimeout(() => {
      if (!isCurrent(id)) return;
      stopMic();
      setMic(peak.current ?? { level: 0, status: "noSignal" });
      void runPaste(id);
    }, MIC_CHECK_MS);
  };

  const busy = phase === "mic" || phase === "paste";
  return (
    <SettingsSection title="Check my setup" description="Checks your microphone, then auto-paste, in a few seconds.">
      <SettingsRow
        title={phase === "mic" ? "Listening… say a few words" : phase === "paste" ? "Testing auto-paste…" : phase === "stopped" ? "Check stopped when the window was minimized" : "Microphone and auto-paste"}
        description="Speak normally while it listens. Then it pastes a test into the app you were just using."
      >
        <button type="button" className="btn s sm" disabled={busy} onClick={() => void run()}>
          {busy ? "Checking…" : phase === "done" || phase === "stopped" ? "Check again" : "Check"}
        </button>
      </SettingsRow>
      {(phase === "mic" || mic || paste) && (
        <div className="sl-inline">
          {phase === "mic" ? <MicCheck level={level?.level ?? 0} status={level?.status} /> : mic && <MicCheck level={mic.level} status={mic.status} />}
          {paste && <PasteResult report={paste} />}
        </div>
      )}
    </SettingsSection>
  );
}

/** Back up settings and the dictionary to a file, or bring history in from other apps. */
function BackupCard({ onOpenImport }: { onOpenImport: () => void }) {
  const [busy, setBusy] = useState<string | null>(null);
  const [notice, setNotice] = useState<ScopedNotice>(null);

  const runBackupAction = async (key: string, fn: () => Promise<void>) => {
    setBusy(key);
    setNotice(null);
    try {
      await fn();
    } catch (e) {
      setNotice({ kind: "err", text: e instanceof Error ? e.message : String(e) });
    } finally {
      setBusy(null);
    }
  };

  return (
    <SettingsSection id="sec-backup-import" title="Back up &amp; import" description={`Move to a new ${deviceName()}, or bring your history from other apps. Fully offline.`}>
      <SettingsRow title="Settings &amp; dictionary backup" description="A .resonantbackup file you can restore anywhere.">
        <span className="set-actions">
          <button
            className="btn s sm"
            type="button"
            disabled={busy !== null}
            onClick={() =>
              void runBackupAction("export", async () => {
                const res = await call("backup.exportLocal");
                if (!res.cancelled && res.ok) setNotice({ kind: "ok", text: res.message ?? "Backup exported." });
              })
            }
          >
            {busy === "export" ? "Exporting…" : "Back up…"}
          </button>
          <button
            className="btn g sm"
            type="button"
            disabled={busy !== null}
            onClick={() =>
              void runBackupAction("import", async () => {
                const res = await call("backup.importLocal");
                if (!res.cancelled && res.ok) setNotice({ kind: "ok", text: res.message ?? "Backup restored." });
              })
            }
          >
            {busy === "import" ? "Restoring…" : "Restore…"}
          </button>
        </span>
      </SettingsRow>
      <SettingsRow title="Import from other apps" description="Dictation and meeting history from other apps.">
        <button className="btn s sm" type="button" onClick={onOpenImport}>
          <Icons.download />
          Import…
        </button>
      </SettingsRow>
      {notice && (
        <div className="sl-inline">
          {notice.kind === "err" ? <div className="scr-err" role="alert">{notice.text}</div> : <small role="status">{notice.text}</small>}
        </div>
      )}
    </SettingsSection>
  );
}

function SupportRequestForm() {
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
      <div className="set set-stack sl-support-form">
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

          <small>
            Sanitized diagnostic report (system info, model &amp; recent app logs — never your dictations) is attached automatically.
          </small>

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
                    includeDiagnostics: true,
                  });
                  setSupportMsg("");
                  setSupportNotice({
                    kind: "ok",
                    text: receipt.state === "savedLocally"
                      ? byPlatform(
                          `Saved locally (${receipt.ticketId}) — export diagnostics below or email team@onresonant.com.`,
                          `Couldn’t reach Resonant, so your request was saved on this PC (${receipt.ticketId}). Email team@onresonant.com and mention that ID so we can follow up.`,
                        )
                      : receipt.diagnosticsAttached
                        ? `Sent with diagnostics — we got your request (${receipt.ticketId}).`
                        : `Sent — we got your request (${receipt.ticketId}).`,
                  });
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
  );
}

