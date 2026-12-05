import { useCallback, useEffect, useState } from "react";
import { Switch } from "@base-ui/react/switch";
import { call, type FullSettings, type PersonalizationStatus, type PrivacyExcludedApps } from "../bridge";
import { Icons } from "../components/Icons";
import { PersonalizationPrivacyCard } from "../components/PersonalizationControls";
import { SettingsHead } from "./Settings";
import "../screens.css";
import { fileManagerName } from "../platform";
import { SettingsSection } from "../components/SettingsLayout";

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

const RETENTION_OPTIONS = [
  { days: 30, label: "30 days" },
  { days: 90, label: "90 days" },
  { days: 180, label: "180 days" },
  { days: 36500, label: "Forever" },
] as const;

export function PrivacyScreen({
  s,
  onUpdate,
  onBack,
  initialAnchor,
  onClearedWorkspace,
}: {
  s: FullSettings | null;
  onUpdate: (patch: Partial<Record<string, boolean | number | string | string[] | null>>) => Promise<void>;
  onBack?: () => void;
  initialAnchor?: string | null;
  onClearedWorkspace: () => void;
}) {
  const [excluded, setExcluded] = useState<PrivacyExcludedApps | null>(null);
  const [pers, setPers] = useState<PersonalizationStatus | null>(null);
  const [busyCloudExamples, setBusyCloudExamples] = useState(false);
  const [newBundle, setNewBundle] = useState("");
  const [confirmClear, setConfirmClear] = useState(false);
  const [clearing, setClearing] = useState(false);
  const [cleared, setCleared] = useState(false);
  const [copiedCurl, setCopiedCurl] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const loadPrivacyData = useCallback(() => {
    Promise.all([call("privacy.excludedApps"), call("personalization.status")])
      .then(([ex, p]) => {
        setExcluded(ex);
        setPers(p);
        setError(null);
      })
      .catch((e) => setError(errorText(e)));
  }, []);

  useEffect(() => {
    loadPrivacyData();
  }, [loadPrivacyData, s?.hipaaMode]);

  const hasPers = Boolean(pers);

  useEffect(() => {
    if (!initialAnchor) return;
    const el = document.getElementById(initialAnchor);
    el?.scrollIntoView({ behavior: "smooth", block: "start" });
  }, [initialAnchor, hasPers]);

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
      setConfirmClear(false);
      setCleared(true);
      onClearedWorkspace();
    } catch (e) {
      setError(errorText(e));
    } finally {
      setClearing(false);
    }
  };

  const toggleCloudExamples = async (enabled: boolean) => {
    setBusyCloudExamples(true);
    setError(null);
    try {
      setPers(await call("personalization.setCloudExamples", { enabled }));
    } catch (e) {
      setError(errorText(e));
    } finally {
      setBusyCloudExamples(false);
    }
  };

  const resetPersonalization = async () => {
    setError(null);
    try {
      setPers(await call("personalization.reset"));
    } catch (e) {
      setError(errorText(e));
      throw e;
    }
  };

  const port = s?.localAPIPort ?? 19222;
  const apiUrl = `http://127.0.0.1:${port}`;
  const curlExample = `curl -s ${apiUrl}/search?q=roadmap`;

  return (
    <section className="col set-page">
      <SettingsHead title="Privacy &amp; Data" sub="Storage, retention, excluded apps, personalization, telemetry, and local HTTP API." onBack={onBack} />

      {error && (
        <div className="scr-err" role="alert">
          <span>{error}</span>
          <button className="btn g sm" type="button" onClick={loadPrivacyData}>Retry</button>
        </div>
      )}

      <div className="set-body">
        <SettingsSection title="Local storage" description="What Resonant keeps on this device, and for how long.">
          <div className="set">
            <div>
              <b>Save audio recordings</b>
              <small>Keep playable audio alongside local dictations and voice memos.</small>
            </div>
            <Switch.Root
              className="sw"
              checked={Boolean(s?.saveAudioEnabled)}
              disabled={!s}
              onCheckedChange={(v) => onUpdate({ saveAudioEnabled: v })}
              aria-label="Save audio recordings"
            >
              <Switch.Thumb className="sw-th" />
            </Switch.Root>
          </div>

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

          <div className="set">
            <div>
              <b>Workspace &amp; Archive folders</b>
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
              checked={Boolean(s?.ambientContextEnabled)}
              disabled={!s || !s.contextMetadataEnabled || Boolean(s.hipaaMode)}
              onCheckedChange={(v) => onUpdate({ ambientContextEnabled: v })}
              aria-label="Ambient local context"
            >
              <Switch.Thumb className="sw-th" />
            </Switch.Root>
          </div>

          <div className="wr-subblock">
            <span className="eyebrow">Excluded apps</span>
            <p className="set-card-desc">Bundle IDs listed here are never read for ambient context.</p>
            <div className="wr-link-form">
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
            </div>

            {(excluded?.runningApps.length ?? 0) > 0 && (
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
        </SettingsSection>

        <PersonalizationPrivacyCard
          pers={pers}
          busyCloudExamples={busyCloudExamples}
          onToggleCloudExamples={toggleCloudExamples}
          onReset={resetPersonalization}
        />

        <SettingsSection title="Telemetry" description="Usage and crash reporting.">
          <div className="set">
            <div>
              <b>Crash diagnostics</b>
              <small>Send anonymized crash reports to help fix stability issues.</small>
            </div>
            <Switch.Root
              className="sw"
              checked={Boolean(s?.crashDiagnosticsEnabled)}
              disabled={!s}
              onCheckedChange={(v) => onUpdate({ crashDiagnosticsEnabled: v })}
              aria-label="Crash diagnostics"
            >
              <Switch.Thumb className="sw-th" />
            </Switch.Root>
          </div>
          <div className="set">
            <div>
              <b>Product analytics</b>
              <small>Share anonymous feature usage counters (never transcripts or audio).</small>
            </div>
            <Switch.Root
              className="sw"
              checked={Boolean(s?.analyticsEnabled)}
              disabled={!s}
              onCheckedChange={(v) => onUpdate({ analyticsEnabled: v })}
              aria-label="Product analytics"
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

        <SettingsSection title="Danger zone" description="These can’t be undone." cardClassName="danger-zone">
          <div className="set">
            <div>
              <b>Clear local workspace data</b>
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
      </div>
    </section>
  );
}
