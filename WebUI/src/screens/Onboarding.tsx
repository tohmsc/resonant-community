import { Fragment, useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import { Switch } from "@base-ui/react/switch";
import { call, onPush, type OnboardingSnapshot } from "../bridge";
import { Icons } from "../components/Icons";
import { Keycap, keyName, keySpec } from "../components/Keys";
import { Mark } from "../components/Mark";
import "../screens.css";
import { displayKeyLabel, shortKey } from "../hotkeys";
import { byPlatform, deviceName, isWindowsPlatform, localizeCopy, thisDevice } from "../platform";

// First run, from first principles: one promise, the access we truly need,
// then one real dictation. Step keys stay `welcome`, `permissions`, `practice`
// and `done` so native analytics and tests keep matching.

type StepId = "welcome" | "permissions" | "practice" | "done";
type PermissionKind = "microphone" | "accessibility" | "inputMonitoring";

const STEP_LABEL: Record<StepId, string> = {
  welcome: "Welcome",
  permissions: "Access",
  practice: "Try it",
  done: "Done",
};

export const PRACTICE_SENTENCE = "Testing Resonant — this is much faster than typing.";
const METER_BARS = 24;

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

/** The trigger as keycaps: "Right Alt" → one cap, "Ctrl + Shift + Space" → three. */
export function triggerKeys(label: string | undefined): string[] {
  const text = shortKey(label?.trim() || "fn");
  // "FN / Globe" is one key; "+" joins a chord.
  const parts = text.includes("+") ? text.split(/\s*\+\s*/).filter(Boolean) : [text];
  return parts.length ? parts : ["fn"];
}

/** The steps this person will actually see. Access only appears when something
 *  is missing, or once they have been there, so nobody clicks through a page of
 *  "Allowed". */
export function visibleSteps(requiredGranted: boolean, sawPermissions: boolean, current: string): StepId[] {
  const showPerms = !requiredGranted || sawPermissions || current === "permissions";
  return showPerms ? ["welcome", "permissions", "practice", "done"] : ["welcome", "practice", "done"];
}

/** Where "Back" goes from each step, skipping an Access step that was never shown. */
export function previousStep(current: string, showsPermissions: boolean): StepId | null {
  switch (current) {
    case "permissions": return "welcome";
    case "practice": return showsPermissions ? "permissions" : "welcome";
    case "done": return "practice";
    default: return null;
  }
}

/** A one-click better trigger when fn is unreliable on this keyboard. */
function fallbackTrigger(snap: OnboardingSnapshot): { id: string; label: string } | null {
  const preferred = snap.triggerOptions.find((o) => o.id === "rightOption" || o.id === "rightAlt")
    ?? snap.triggerOptions.find((o) => /right (option|alt)/i.test(o.label));
  if (!preferred || preferred.id === snap.triggerKey) return null;
  return preferred;
}

function Stepper({ steps, current }: { steps: StepId[]; current: string }) {
  const at = Math.max(0, steps.indexOf(current as StepId));
  return (
    <ol className="onb-steps" aria-label="Setup progress">
      {steps.map((id, i) => {
        const state = i < at ? "done" : i === at ? "current" : "todo";
        return (
          <li key={id} className="onb-step" data-state={state} aria-current={state === "current" ? "step" : undefined}>
            <span className="onb-step-mark" aria-hidden="true">{state === "done" ? <Icons.check /> : null}</span>
            <span className="onb-step-label">{STEP_LABEL[id]}</span>
            {state === "done" && <span className="sr-only">, done</span>}
          </li>
        );
      })}
    </ol>
  );
}

/** The trigger drawn as the physical key(s); pressed while recording. */
function TriggerCaps({ label, on, size = "hero" }: { label: string | undefined; on?: boolean; size?: "hero" | "row" }) {
  const keys = triggerKeys(label);
  return (
    <span className={"keys onb-caps" + (size === "hero" ? " onb-caps-hero" : "")} data-on={on || undefined}>
      {keys.map((k, i) => (
        <Fragment key={i}>
          {i > 0 && <span className="keys-plus"><span aria-hidden="true">+</span><span className="sr-only"> plus </span></span>}
          <Keycap k={keySpec(k)} on={on} />
        </Fragment>
      ))}
    </span>
  );
}

function Chord({ keys }: { keys: string[] }) {
  return (
    <span className="keys onb-caps">
      {keys.map((k, i) => (
        <Fragment key={i}>
          {i > 0 && <span className="keys-plus"><span aria-hidden="true">+</span><span className="sr-only"> plus </span></span>}
          <Keycap k={keySpec(k)} />
        </Fragment>
      ))}
    </span>
  );
}

function Meter({ levels }: { levels: number[] }) {
  return (
    <div className="onb-meter" role="meter" aria-label="Microphone level" aria-valuemin={0} aria-valuemax={100}
      aria-valuenow={Math.round((levels[levels.length - 1] ?? 0) * 100)}>
      {levels.map((l, i) => (
        <span key={i} className="onb-meter-bar" style={{ height: `${Math.round(12 + Math.min(1, l) * 88)}%` }} />
      ))}
    </div>
  );
}

function Tag({ tone, children }: { tone: "req" | "opt" | "ok"; children: ReactNode }) {
  return <span className="onb-tag" data-tone={tone}>{children}</span>;
}

export function Onboarding() {
  const [snap, setSnap] = useState<OnboardingSnapshot | null>(null);
  const [levels, setLevels] = useState<number[]>(() => Array(METER_BARS).fill(0));
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [agentAccess, setAgentAccess] = useState(true);
  const [sawPermissions, setSawPermissions] = useState(false);
  const agentTouched = useRef(false);
  const padRef = useRef<HTMLTextAreaElement>(null);
  const windows = isWindowsPlatform();

  const apply = useCallback((next: OnboardingSnapshot) => {
    setSnap(next);
    if (!agentTouched.current) setAgentAccess(next.agentAccessEnabled);
    if (next.step === "permissions") setSawPermissions(true);
  }, []);

  const load = useCallback(() => {
    return call("onboarding.state")
      .then((res) => { apply(res); setError(null); })
      .catch((e) => setError(errorText(e)));
  }, [apply]);

  useEffect(() => {
    load().then(() => call("app.ready").catch(() => undefined));
    return onPush((e) => {
      if (e.name === "onboarding.changed") {
        if (e.payload) apply(e.payload);
      } else if (e.name === "mic.level") {
        const level = e.payload.active === false ? 0 : Math.max(0, Math.min(1, e.payload.level));
        setLevels((prev) => [...prev.slice(1), level]);
      } else if (e.name === "models.changed") {
        load();
      }
    });
  }, [load, apply]);

  /** Every action goes through here: one in flight at a time, errors shown, never stuck busy. */
  const run = async (key: string, fn: () => Promise<OnboardingSnapshot | void | unknown>) => {
    setBusy(key);
    setError(null);
    try {
      const res = await fn();
      if (res && typeof res === "object" && "step" in (res as object)) apply(res as OnboardingSnapshot);
      return true;
    } catch (e) {
      setError(errorText(e));
      return false;
    } finally {
      setBusy(null);
    }
  };

  const setStep = (step: StepId) => run(`step:${step}`, () => call("onboarding.setStep", { step }));
  const requestPermission = (kind: PermissionKind) => run(`perm:${kind}`, () => call("onboarding.requestPermission", { kind }));
  const selectTrigger = (trigger: string) => run("trigger", () => call("onboarding.selectTrigger", { trigger }));
  const selectMic = (selection: string) => run("mic", () => call("onboarding.selectMic", { selection }));
  const downloadModel = () => run("model", () => call("onboarding.downloadModel"));
  const checkMicAgain = () => run("refresh", async () => {
    await call("mic.refresh");
    return call("onboarding.state");
  });
  const skipPractice = () => run("skip", async () => {
    const after = await call("onboarding.skipPractice");
    // macOS stays on the step and unlocks Continue; Windows jumps ahead. Land on Done either way.
    return after.step === "done" ? after : call("onboarding.setStep", { step: "done" });
  });
  const finish = () => run("finish", () => call("onboarding.finish", { enableAgentAccess: agentAccess }));

  const current = (snap?.step ?? "welcome") as StepId;
  const perms = snap?.permissions;
  const requiredGranted = Boolean(perms?.microphone && perms?.accessibility);
  const steps = visibleSteps(requiredGranted, sawPermissions, current);
  const back = previousStep(current, steps.includes("permissions"));
  const triggerLabel = snap ? displayKeyLabel(snap.triggerKeyLabel) : undefined;
  // Spoken name for copy: "fn", "Right Option", "Right Alt", "Ctrl + Shift + Space".
  const triggerName = triggerKeys(triggerLabel).map((k) => keyName(keySpec(k), windows ? "pc" : "mac")).join(" + ");
  const memoAvailable = !triggerKeys(triggerLabel).some((k) => keySpec(k).id === "control");
  const hold = (snap?.hotkeyMode ?? "hold") !== "toggle";
  const model = snap?.model;
  const pct = Math.round(Math.max(0, Math.min(1, model?.progress ?? 0)) * 100);
  const recording = Boolean(snap?.isRecording);
  const finishing = Boolean(snap?.isFinishingCapture);
  const practiceReady = Boolean(model?.ready);
  const hasPreview = Boolean(snap?.practicePreview);
  const noMics = (snap?.availableMics.length ?? 0) === 0;
  const micAttention = Boolean(snap?.lastFailureWasMicrophoneStart) || noMics;

  // Practice: keep the pad focused so text dictated into this window lands
  // somewhere visible instead of beeping at nothing.
  useEffect(() => {
    if (current === "practice" && practiceReady && !recording && !finishing && !hasPreview) {
      padRef.current?.focus({ preventScroll: true });
    }
  }, [current, practiceReady, recording, finishing, hasPreview]);

  // Clear the meter between takes so a new attempt starts from silence.
  useEffect(() => {
    if (!recording) setLevels(Array(METER_BARS).fill(0));
  }, [recording]);

  const getStarted = () => setStep(requiredGranted ? "practice" : "permissions");

  return (
    <div className="onb-shell" data-step={current} data-ready={snap ? "" : undefined}>
      <header className="onb-top" data-drag>
        <Stepper steps={steps} current={current} />
      </header>

      <main className="onb-main">
        <div className="onb-body">
          {error && (
            <div className="scr-err onb-err" role="alert">
              <span>{error}</span>
              <button type="button" className="btn g sm" onClick={() => setError(null)}>Dismiss</button>
            </div>
          )}

          {current === "welcome" && (
            <section className="onb-stage onb-welcome" aria-labelledby="onb-h">
              <div className="onb-mark" aria-hidden="true"><Mark size={40} /></div>
              <h1 id="onb-h" className="onb-title">Speak anywhere, stay private</h1>
              <p className="onb-lead">
                Resonant types what you say into any app. It all runs on {thisDevice()}, so your voice never leaves it.
              </p>
              <ul className="onb-points">
                <li><Icons.memo /><span><b>Talk instead of type</b><small>Hold one key, speak, let go. The text appears where your cursor is.</small></span></li>
                <li><Icons.shield /><span><b>Private by design</b><small>Transcribed locally on your {deviceName()}. No cloud, no account needed.</small></span></li>
                <li><Icons.vault /><span><b>Memos and meetings too</b><small>Everything is saved to your own vault on this {deviceName()}.</small></span></li>
              </ul>
              {model && !model.ready && (model.isDownloading || model.statusText) && !model.error && (
                <p className="onb-quiet" aria-live="polite">
                  <span className="onb-spin" aria-hidden="true" />
                  {model.isDownloading ? `Getting ${model.displayName} ready in the background · ${pct}%` : `Loading ${model.displayName}…`}
                </p>
              )}
              {model?.ready && (
                <p className="onb-quiet"><Icons.check />{model.displayName} is ready</p>
              )}
            </section>
          )}

          {current === "permissions" && (
            <section className="onb-stage" aria-labelledby="onb-h">
              <h1 id="onb-h" className="onb-title">
                {windows ? (perms?.microphone ? "Microphone connected" : "Connect a microphone") : requiredGranted ? "You’re all set" : "Two quick permissions"}
              </h1>
              <p className="onb-lead">
                {windows
                  ? "Resonant needs a microphone it’s allowed to use. Nothing is recorded until you press your key."
                  : "So Resonant can hear you and type for you. Nothing is recorded until you press your key."}
              </p>

              <div className="onb-perms">
                <PermissionRow
                  icon={<Icons.mic />}
                  title="Microphone"
                  required
                  granted={Boolean(perms?.microphone)}
                  desc={windows ? "Connect a microphone or allow microphone access in Windows Settings." : "Hears your voice so it can be transcribed on this Mac."}
                  hint={windows
                    ? "Plugged one in or changed the setting? Check again."
                    : perms?.microphoneNotDetermined ? null : "Turn on Resonant under Microphone in System Settings. We’ll notice right away."}
                  action={perms?.microphoneNotDetermined && !windows ? "Allow" : "Open Settings"}
                  busy={busy === "perm:microphone"}
                  onAction={() => requestPermission("microphone")}
                  extra={windows && !perms?.microphone ? (
                    <button type="button" className="btn s sm" disabled={busy === "refresh"} onClick={checkMicAgain}>
                      {busy === "refresh" ? "Checking…" : "Check again"}
                    </button>
                  ) : null}
                />
                {!windows && (
                  <PermissionRow
                    icon={<Icons.pen />}
                    title="Accessibility"
                    required
                    granted={Boolean(perms?.accessibility)}
                    desc="Lets Resonant type your words into the app you’re using."
                    hint={perms?.accessibilityPromptFired ? "Turn on Resonant under Accessibility in System Settings. We’ll notice right away." : null}
                    action={perms?.accessibilityPromptFired ? "Open Settings" : "Allow"}
                    busy={busy === "perm:accessibility"}
                    onAction={() => requestPermission("accessibility")}
                  />
                )}
                {!windows && (
                  <PermissionRow
                    icon={<Icons.shortcut />}
                    title="Input Monitoring"
                    granted={Boolean(perms?.inputMonitoring)}
                    desc={`Makes ${triggerName} work in every app, even in password fields.`}
                    hint={perms?.inputMonitoringPromptFired && !perms?.inputMonitoring ? "Turn on Resonant under Input Monitoring in System Settings." : null}
                    action={perms?.inputMonitoringPromptFired ? "Open Settings" : "Allow"}
                    secondary
                    busy={busy === "perm:inputMonitoring"}
                    onAction={() => requestPermission("inputMonitoring")}
                  />
                )}
              </div>

              {requiredGranted && (
                <p className="onb-ok" role="status"><Icons.check />Everything Resonant needs is on. Next, try it once.</p>
              )}
            </section>
          )}

          {current === "practice" && snap && (
            <section className="onb-stage onb-practice" aria-labelledby="onb-h">
              {!practiceReady ? (
                <ModelPrep snap={snap} pct={pct} busy={busy === "model"} onDownload={downloadModel} />
              ) : hasPreview && !recording && !finishing ? (
                <div className="onb-result" role="status">
                  <span className="onb-badge-ok" aria-hidden="true"><Icons.check /></span>
                  <h1 id="onb-h" className="onb-title">It works</h1>
                  <blockquote className="onb-quote">“{snap.practicePreview}”</blockquote>
                  <p className="onb-lead">
                    {snap.deliveredAppName ? <>Delivered to <b>{snap.deliveredAppName}</b>.</> : "Captured right here, without touching the keyboard."}
                    {" "}Want another go? {hold ? "Hold" : "Press"} {triggerName} again.
                  </p>
                </div>
              ) : snap.practiceOutcome === "already_activated" && !recording && !finishing ? (
                <div className="onb-result" role="status">
                  <span className="onb-badge-ok" aria-hidden="true"><Icons.check /></span>
                  <h1 id="onb-h" className="onb-title">You’ve dictated here before</h1>
                  <p className="onb-lead">Continue whenever you like, or {hold ? "hold" : "press"} your key to test it once more.</p>
                  <TriggerCaps label={triggerLabel} />
                </div>
              ) : (
                <>
                  <h1 id="onb-h" className="onb-title">
                    {recording ? "Listening…" : finishing ? "Transcribing…" : hold ? `Hold ${triggerName} and read this` : `Press ${triggerName} and read this`}
                  </h1>
                  <div className="onb-hero" data-phase={recording ? "recording" : finishing ? "finishing" : "idle"}>
                    <TriggerCaps label={triggerLabel} on={recording} />
                    {recording ? (
                      <div className="onb-live" aria-live="polite">
                        <span className="onb-live-dot" aria-hidden="true" />
                        <Meter levels={levels} />
                      </div>
                    ) : finishing ? (
                      <p className="onb-quiet" aria-live="polite"><span className="onb-spin" aria-hidden="true" />Turning your words into text</p>
                    ) : (
                      <p className="onb-hint">
                        {hold ? "Hold the key, say the sentence, then let go." : "Press once, say the sentence, press again."}
                      </p>
                    )}
                  </div>
                  <p className="onb-sample">“{PRACTICE_SENTENCE}”</p>
                  {(snap.failedAttempts ?? 0) > 0 && !recording && !finishing && (
                    <p className="onb-coach" role="alert">
                      {snap.lastFailureWasMicrophoneStart
                        ? noMics
                          ? "No microphone found. Connect one, then check again."
                          : "The microphone didn’t start. Pick another one below, or check again."
                        : `Didn’t catch any speech. Keep ${hold ? "holding" : "recording with"} ${triggerName} a second longer while you speak, or switch your mic below.`}
                    </p>
                  )}
                  <textarea
                    ref={padRef}
                    className="onb-pad"
                    rows={2}
                    aria-label="Practice text"
                    placeholder="Your words land here, or in any app you click into."
                    spellCheck={false}
                  />
                </>
              )}

              {snap.fnFallbackReason && fallbackTrigger(snap) && (
                <div className="onb-note" role="note">
                  <span>{localizeCopy(snap.fnFallbackReason)}</span>
                  <button type="button" className="btn s sm" disabled={busy === "trigger"}
                    onClick={() => selectTrigger(fallbackTrigger(snap)!.id)}>
                    Use {displayKeyLabel(fallbackTrigger(snap)!.label)}
                  </button>
                </div>
              )}

              <div className="onb-controls">
                <label className="onb-ctl">
                  <span className="onb-ctl-label">Key</span>
                  <span className="set-select-wrap">
                    <select className="set-select" aria-label="Trigger key" value={snap.triggerKey}
                      disabled={busy === "trigger" || recording}
                      onChange={(e) => selectTrigger(e.target.value)}>
                      {snap.triggerOptions.map((opt) => (
                        <option key={opt.id} value={opt.id}>{displayKeyLabel(opt.label)}</option>
                      ))}
                    </select>
                    <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
                  </span>
                </label>
                {(snap.showsMicrophonePicker || micAttention) && (
                  <label className="onb-ctl" data-attention={micAttention || undefined}>
                    <span className="onb-ctl-label">Mic</span>
                    <span className="set-select-wrap">
                      <select className="set-select" aria-label="Microphone" value={snap.selectedMic}
                        disabled={busy === "mic" || recording}
                        onChange={(e) => selectMic(e.target.value)}>
                        <option value="automatic">Automatic</option>
                        <option value="systemDefault">System default</option>
                        {snap.availableMics.map((m) => (
                          <option key={m.uid} value={m.uid}>{m.name}</option>
                        ))}
                      </select>
                      <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
                    </span>
                    {micAttention && (
                      <button type="button" className="btn s sm" disabled={busy === "refresh"} onClick={checkMicAgain}>
                        {busy === "refresh" ? "Checking…" : "Check again"}
                      </button>
                    )}
                  </label>
                )}
              </div>
            </section>
          )}

          {current === "done" && (
            <section className="onb-stage onb-done" aria-labelledby="onb-h">
              <span className="onb-badge-ok" aria-hidden="true"><Icons.check /></span>
              <h1 id="onb-h" className="onb-title">You’re ready</h1>
              <p className="onb-lead">
                {byPlatform("Resonant waits in your menu bar.", "Resonant waits in your system tray.")} These work in any app:
              </p>
              <dl className="onb-shortcuts">
                <div><dt>Dictate anywhere</dt><dd><span className="onb-verb">{hold ? "Hold" : "Press"}</span><Chord keys={triggerKeys(triggerLabel)} /></dd></div>
                {memoAvailable && (
                  <div><dt>Voice memo</dt><dd><span className="onb-verb">{hold ? "Hold" : "Press"}</span><Chord keys={[...triggerKeys(triggerLabel), "Control"]} /></dd></div>
                )}
                <div><dt>Meetings</dt><dd><span className="onb-auto">Join a call, Resonant offers to take notes</span></dd></div>
              </dl>

              {(snap?.detectedAgentClients.length ?? 0) > 0 && (
                <div className="set-card onb-agent">
                  <div className="set">
                    <div>
                      <b id="onb-agent-t">Let AI coding tools use Resonant</b>
                      <small>MCP and local API for {snap?.detectedAgentClients.join(", ")}. Change it anytime in Settings.</small>
                    </div>
                    <Switch.Root
                      className="sw"
                      checked={agentAccess}
                      onCheckedChange={(v) => { agentTouched.current = true; setAgentAccess(v); }}
                      aria-labelledby="onb-agent-t"
                    >
                      <Switch.Thumb className="sw-th" />
                    </Switch.Root>
                  </div>
                </div>
              )}
            </section>
          )}
        </div>
      </main>

      <footer className="onb-foot">
        <div className="onb-foot-l">
          {back && (
            <button className="btn g" type="button" disabled={busy !== null && busy !== "refresh"} onClick={() => setStep(back)}>
              Back
            </button>
          )}
        </div>
        <div className="onb-foot-r">
          {current === "practice" && snap?.skipReason && !snap.canContinuePractice && (
            <button className="btn g" type="button" disabled={busy === "skip"} onClick={skipPractice}
              data-tip="You can try dictation later from anywhere">
              Skip for now
            </button>
          )}
          {current === "welcome" && (
            <button className="btn p" type="button" disabled={!snap || busy !== null} onClick={getStarted}>
              Get started
            </button>
          )}
          {current === "permissions" && (
            <button className="btn p" type="button" disabled={!requiredGranted || busy !== null} onClick={() => setStep("practice")}
              data-tip={requiredGranted ? undefined : windows ? "Connect a microphone first" : "Allow Microphone and Accessibility first"}>
              Continue
            </button>
          )}
          {current === "practice" && (
            <button className="btn p" type="button" disabled={!snap?.canContinuePractice || busy !== null} onClick={() => setStep("done")}
              data-tip={snap?.canContinuePractice ? undefined : "Dictate once to continue"}>
              Continue
            </button>
          )}
          {current === "done" && (
            <button className="btn p" type="button" disabled={busy !== null} onClick={finish}>
              {busy === "finish" ? "Opening Resonant…" : "Start using Resonant"}
            </button>
          )}
        </div>
      </footer>
    </div>
  );
}

function PermissionRow({ icon, title, desc, hint, required, secondary, granted, action, busy, onAction, extra }: {
  icon: ReactNode; title: string; desc: string; hint: string | null; required?: boolean; secondary?: boolean;
  granted: boolean; action: string; busy: boolean; onAction: () => void; extra?: ReactNode;
}) {
  return (
    <div className="onb-perm" data-granted={granted || undefined} data-optional={!required || undefined}>
      <span className="onb-perm-ic" aria-hidden="true">{icon}</span>
      <div className="onb-perm-text">
        <b>{title}{required ? <Tag tone="req">Required</Tag> : <Tag tone="opt">Optional</Tag>}</b>
        <small>{desc}</small>
        {!granted && hint && <small className="onb-perm-hint">{hint}</small>}
      </div>
      <div className="onb-perm-act">
        {granted ? (
          <Tag tone="ok"><Icons.check />Allowed</Tag>
        ) : (
          <>
            {extra}
            <button className={"btn sm " + (secondary ? "s" : "p")} type="button" disabled={busy} onClick={onAction}>{action}</button>
          </>
        )}
      </div>
    </div>
  );
}

function ModelPrep({ snap, pct, busy, onDownload }: { snap: OnboardingSnapshot; pct: number; busy: boolean; onDownload: () => void }) {
  const m = snap.model;
  const loading = !m.isDownloading && !m.error && Boolean(m.statusText);
  return (
    <div className="onb-prep">
      <h1 id="onb-h" className="onb-title">
        {m.error ? "The speech model didn’t download" : m.isDownloading ? "Getting your speech model ready" : loading ? "Almost ready" : "One download, then you’re offline"}
      </h1>
      <p className="onb-lead">
        {m.error
          ? "Check your connection and try again. You can also skip and set it up later."
          : m.isDownloading || loading
            ? "This happens once. You can try dictation the moment it finishes."
            : `${m.displayName} runs on ${thisDevice()}. After this one-time download it works without internet.`}
      </p>
      <div className="onb-prep-card set-card">
        <div className="onb-prep-row">
          <b>{m.displayName}</b>
          {m.isDownloading && <span className="onb-pct">{pct}%</span>}
        </div>
        {(m.isDownloading || loading) && (
          <div className="onb-bar" role="progressbar" aria-label={`${m.displayName} download`} aria-valuemin={0} aria-valuemax={100}
            aria-valuenow={m.isDownloading ? pct : undefined} data-indeterminate={loading || undefined}>
            <span style={m.isDownloading ? { width: `${pct}%` } : undefined} />
          </div>
        )}
        <small className={m.error ? "onb-prep-err" : undefined}>
          {m.error ?? m.statusText ?? (m.isDownloading ? `Downloading ${m.displayName}…` : "Not downloaded yet")}
        </small>
        {!m.isDownloading && !loading && (
          <button type="button" className="btn p" disabled={busy} onClick={onDownload}>
            {m.error ? "Retry download" : `Download ${m.displayName}`}
          </button>
        )}
      </div>
    </div>
  );
}
