import { useCallback, useEffect, useState } from "react";
import { Switch } from "@base-ui/react/switch";
import { call, type FullSettings, type PrivacyExcludedApps } from "../bridge";
import { Icons } from "../components/Icons";
import "../screens.css";
import { fileManagerName, isWindowsPlatform, thisDevice } from "../platform";
import { PresetSegmented, SettingsAdvanced, SettingsHead, SettingsRow, SettingsSection } from "../components/SettingsLayout";
import { helpImprovePatch, helpImproveState, keepAudioPatch, keepAudioState, ON_OFF_OPTIONS } from "../mergedControls";
import { clearAllMeetingEditDrafts } from "../meetingEditDrafts";

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

const RETENTION_OPTIONS = [
  { days: 30, label: "30 days" },
  { days: 90, label: "90 days" },
  { days: 180, label: "180 days" },
  { days: 36500, label: "Forever" },
] as const;

export function PrivacyScreen({
  s,
  settingsError,
  onRetrySettings,
  onUpdate,
  onBack,
  onClearedWorkspace,
}: {
  s: FullSettings | null;
  settingsError?: string | null;
  onRetrySettings?: () => void;
  onUpdate: (patch: Partial<Record<string, boolean | number | string | string[] | null>>) => Promise<void>;
  onBack?: () => void;
  onClearedWorkspace: () => void;
}) {
  const [excluded, setExcluded] = useState<PrivacyExcludedApps | null>(null);
  const [newBundle, setNewBundle] = useState("");
  const [confirmClear, setConfirmClear] = useState(false);
  const [clearing, setClearing] = useState(false);
  const [cleared, setCleared] = useState(false);
  const [copiedCurl, setCopiedCurl] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const loadPrivacyData = useCallback(() => {
    call("privacy.excludedApps")
      .then((ex) => {
        setExcluded(ex);
        setError(null);
      })
      .catch((e) => setError(errorText(e)));
  }, []);

  useEffect(() => {
    loadPrivacyData();
  }, [loadPrivacyData, s?.hipaaMode]);

  const addBundle = async (bundleId: string) => {
    if (!bundleId.trim()) return;
    setError(null);
    try {
      setExcluded(await call("privacy.addExcludedApp", { bundleId: bundleId.trim() }));
      setNewBundle("");
    } catch (e) {
      setError(errorText(e));
    }
  };

  const removeBundle = async (bundleId: string) => {
    setError(null);
    try {
      setExcluded(await call("privacy.removeExcludedApp", { bundleId }));
    } catch (e) {
      setError(errorText(e));
    }
  };
  const clearWorkspace = async () => {
    setClearing(true);
    setError(null);
    try {
      await call("workspace.clear");
      clearAllMeetingEditDrafts();
      setConfirmClear(false);
      setCleared(true);
      onClearedWorkspace();
    } catch (e) {
      setError(errorText(e));
    } finally {
      setClearing(false);
    }
  };

  const port = s?.localAPIPort ?? 19222;
  const apiUrl = `http://127.0.0.1:${port}`;
  const curlExample = `curl -s ${apiUrl}/search?q=roadmap`;

  const hipaa = Boolean(s?.hipaaMode);
  const win = isWindowsPlatform();
  const winHipaaAudioOff = hipaa && win;
  const audio = winHipaaAudioOff ? "off" : keepAudioState(s);
  const share = helpImproveState(s);
  const shownError = error ?? settingsError ?? null;

  return (
    <section className="col set-page">
      <SettingsHead title="Privacy" sub="What Resonant keeps, what it reads, and what it shares." onBack={onBack} />

      {shownError && (
        <div className="scr-err" role="alert">
          <span>{shownError}</span>
          <button className="btn g sm" type="button" onClick={() => { loadPrivacyData(); onRetrySettings?.(); }}>Retry</button>
        </div>
      )}

      <div className="set-body">
        <SettingsSection id="sec-your-data" title="Your data" description={`Everything stays on ${thisDevice()}.`}>
          <div className="set">
            <div>
              <b>History retention</b>
              <small>Automatically purge local workspace items older than this window.</small>
            </div>
            <span className="set-select-wrap">
              <select
                className="set-select"
                aria-label="History retention"
                disabled={!s}
                value={String(s?.historyRetentionDays ?? 90)}
                onChange={(e) => onUpdate({ historyRetentionDays: Number(e.target.value) })}
              >
                {RETENTION_OPTIONS.map((opt) => (
                  <option key={opt.days} value={String(opt.days)}>{opt.label}</option>
                ))}
              </select>
              <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
            </span>
          </div>

          <SettingsRow
            id="sec-keep-audio"
            title="Keep audio recordings"
            description={
              winHipaaAudioOff
                ? "Off while HIPAA mode is on."
                : audio === "custom"
                  ? (s?.saveAudioEnabled ? "Custom: dictation and memo audio is kept, meeting audio isn’t." : "Custom: meeting audio is kept, dictation and memo audio isn’t.")
                  : "Keep playable audio for dictations, memos and meetings, so you can replay and re-transcribe them."
            }
          >
            <PresetSegmented label="Keep audio recordings" value={audio} options={ON_OFF_OPTIONS} disabled={!s || winHipaaAudioOff} onChange={(v) => void onUpdate(keepAudioPatch(v))} />
          </SettingsRow>

          <div className="set">
            <div>
              <b>App context</b>
              <small>Attach active app name, window title, and URL metadata to dictations.</small>
            </div>
            <Switch.Root
              className="sw"
              checked={Boolean(s?.contextMetadataEnabled)}
              disabled={!s}
              onCheckedChange={(v) => onUpdate({ contextMetadataEnabled: v })}
              aria-label="App context"
            >
              <Switch.Thumb className="sw-th" />
            </Switch.Root>
          </div>

        </SettingsSection>

        <SettingsSection id="sec-sharing" title="Sharing" description="Anonymous counts and crash reports help fix bugs. Never your words, audio or screen.">
          <SettingsRow
            title="Help improve Resonant"
            description={
              hipaa
                ? "Off while HIPAA Mode is on."
                : share === "custom"
                  ? (s?.analyticsEnabled !== false ? "Custom: usage analytics on, crash reports off." : "Custom: crash reports on, usage analytics off.")
                  : "Share anonymous feature usage and crash reports."
            }
          >
            <PresetSegmented label="Help improve Resonant" value={share} options={ON_OFF_OPTIONS} disabled={!s || hipaa} onChange={(v) => void onUpdate(helpImprovePatch(v))} />
          </SettingsRow>
          <SettingsRow
            id="sec-hipaa"
            title="HIPAA mode"
            description={hipaa
              ? (win
                  ? "Analytics, crash reports, extended telemetry, audio recordings, ambient context, cloud correction examples and Remote MCP URLs stay off."
                  : "Analytics, crash reports, extended telemetry, ambient context, cloud correction examples and Remote MCP URLs stay off.")
              : (win
                  ? "Turn on to keep analytics, crash reports, audio recordings, ambient context, cloud correction examples and Remote MCP URLs off."
                  : "Turn on to keep analytics, crash reports, ambient context, cloud correction examples and Remote MCP URLs off.")}
          >
            <Switch.Root className="sw" checked={hipaa} disabled={!s} onCheckedChange={(v) => void onUpdate({ hipaaMode: v })} aria-label="HIPAA mode">
              <Switch.Thumb className="sw-th" />
            </Switch.Root>
          </SettingsRow>
          {Boolean(s?.cloudPersonalizationExamplesEnabled && !hipaa) && (
            <SettingsRow
              id="sec-cloud-examples"
              title="Share correction examples"
              description="Sends up to three prior correction snippets with cloud cleanup using limited automatic redaction. Turn off to stop sending correction snippets."
            >
              <button
                className="btn s sm"
                type="button"
                disabled={!s}
                onClick={() => void onUpdate({ cloudPersonalizationExamplesEnabled: false })}
              >
                Turn off
              </button>
            </SettingsRow>
          )}
        </SettingsSection>

        <SettingsSection id="sec-danger-zone" title="Danger zone" description="These can’t be undone." cardClassName="danger-zone">
          <div className="set">
            <div>
              <b>Clear local data</b>
              <small>Removes all dictations, memos, meetings, journal history, archive files, and stats. Account and settings remain.</small>
            </div>
            {confirmClear ? (
              <div className="wr-link-acts">
                <button className="btn sm danger" type="button" disabled={clearing} onClick={clearWorkspace}>
                  {clearing ? "Clearing…" : "Confirm Clear"}
                </button>
                <button className="btn g sm" type="button" disabled={clearing} onClick={() => setConfirmClear(false)}>
                  Cancel
                </button>
              </div>
            ) : (
              <button className="btn sm danger-o" type="button" onClick={() => { setCleared(false); setConfirmClear(true); }}>
                Clear…
              </button>
            )}
          </div>
          {cleared && <small role="status">Local workspace cleared.</small>}
        </SettingsSection>
        <SettingsAdvanced>
          <SettingsSection title="Workspace folders" description={`Open the local Resonant folder or Markdown archive in ${fileManagerName()}.`}>
          <div className="set">
            <div>
              <b>Workspace &amp; archive</b>
              <small>Open the local Resonant folder or Markdown archive in {fileManagerName()}.</small>
            </div>
            <div className="wr-link-acts">
              <button className="btn s sm" type="button" onClick={() => call("vault.reveal")}>Workspace</button>
              <button className="btn s sm" type="button" onClick={() => call("vault.revealArchive")}>Archive</button>
            </div>
          </div>
          </SettingsSection>

          <SettingsSection title="Context capture" description="What Resonant may read from the app you’re in.">
          <div className="set">
            <div>
              <b>Ambient local context</b>
              <small>
                {s?.hipaaMode
                  ? "Unavailable while HIPAA Mode is enabled."
                  : !s?.contextMetadataEnabled
                    ? "Turn on App context first to build a local activity timeline."
                    : "Builds a local activity timeline from active windows, pages, and visible context."}
              </small>
            </div>
            <Switch.Root
              className="sw"
              checked={Boolean(s?.ambientContextEnabled && !hipaa)}
              disabled={!s || !s.contextMetadataEnabled || Boolean(s.hipaaMode)}
              onCheckedChange={(v) => onUpdate({ ambientContextEnabled: v })}
              aria-label="Ambient local context"
            >
              <Switch.Thumb className="sw-th" />
            </Switch.Root>
          </div>

          {(s?.ambientContextEnabled || (excluded?.excluded.length ?? 0) > 0) && (
          <div className="wr-subblock">
            <span className="eyebrow">Excluded apps</span>
            <p className="set-card-desc">Bundle IDs listed here are never read for ambient context.</p>
            {s?.ambientContextEnabled && <div className="wr-link-form">
              <input
                className="ai-input"
                placeholder="com.example.app"
                value={newBundle}
                onChange={(e) => setNewBundle(e.target.value)}
                onKeyDown={(e) => { if (e.key === "Enter") addBundle(newBundle); }}
                aria-label="Bundle ID to exclude"
              />
              <button className="btn s sm" type="button" disabled={!newBundle.trim()} onClick={() => addBundle(newBundle)}>
                Exclude
              </button>
            </div>}

            {s?.ambientContextEnabled && (excluded?.runningApps.length ?? 0) > 0 && (
              <div className="pr-chips">
                {excluded!.runningApps.slice(0, 8).map((app) => (
                  <button key={app.bundleId} type="button" className="md-ask-chip" onClick={() => addBundle(app.bundleId)}>
                    + {app.name}
                  </button>
                ))}
              </div>
            )}

            <div className="wr-links-list">
              {(excluded?.excluded ?? []).map((app) => (
                <div className="set" key={app.bundleId}>
                  <div>
                    <b>{app.name}</b>
                    <small>{app.bundleId}</small>
                  </div>
                  <button className="btn g sm" type="button" onClick={() => removeBundle(app.bundleId)} aria-label={`Remove ${app.bundleId}`}>
                    <Icons.x />
                  </button>
                </div>
              ))}
            </div>
          </div>
          )}
          </SettingsSection>

          <SettingsSection id="sec-telemetry" title="Telemetry" description="Richer anonymous diagnostics for Labs features.">
          <div className="set">
            <div>
              <b>Extended usage &amp; Labs telemetry</b>
              <small>
                {s?.hipaaMode
                  ? "Unavailable while HIPAA Mode is enabled."
                  : s?.analyticsEnabled === false
                    ? "Turn on Product analytics first to share extended Labs and diagnostics telemetry."
                    : "Share richer anonymous Labs flag, indicator, and diagnostics telemetry to understand experimental features (never transcripts, audio, or personal text). Turning on a Labs feature enables this automatically."}
              </small>
            </div>
            <Switch.Root
              className="sw"
              checked={Boolean(s?.extendedTelemetryEnabled && s?.analyticsEnabled !== false && !s?.hipaaMode)}
              disabled={!s || s.analyticsEnabled === false || Boolean(s.hipaaMode)}
              onCheckedChange={(v) => onUpdate({ extendedTelemetryEnabled: v })}
              aria-label="Extended usage & Labs telemetry"
            >
              <Switch.Thumb className="sw-th" />
            </Switch.Root>
          </div>
          </SettingsSection>

        <SettingsSection title="Local HTTP API" description="Let local tools search your workspace on 127.0.0.1." action={<><span className={"set-badge" + (s?.localAPIRunning ? " on" : "")}>
              <span className="set-dot" aria-hidden="true" />
              {s?.localAPIRunning ? `127.0.0.1:${port}` : "Off"}
            </span></>}>
          <div className="set">
            <div>
              <b>Enable localhost HTTP API</b>
              <small>Exposes local workspace search and context endpoints on 127.0.0.1 only (requires Bearer token).</small>
            </div>
            <Switch.Root
              className="sw"
              checked={Boolean(s?.localAPIEnabled)}
              disabled={!s}
              onCheckedChange={(v) => onUpdate({ localAPIEnabled: v })}
              aria-label="Enable localhost HTTP API"
            >
              <Switch.Thumb className="sw-th" />
            </Switch.Root>
          </div>
          <div className="set">
            <code className="pr-code">{curlExample}</code>
            <button
              className="btn s sm"
              type="button"
              onClick={() => {
                call("clipboard.write", { text: curlExample }).then(() => {
                  setCopiedCurl(true);
                  window.setTimeout(() => setCopiedCurl(false), 1600);
                });
              }}
            >
              {copiedCurl ? "Copied" : "Copy cURL"}
            </button>
          </div>
        </SettingsSection>

        </SettingsAdvanced>
      </div>
    </section>
  );
}
