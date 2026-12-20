import { useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import { Switch } from "@base-ui/react/switch";
import { call, onPush, type FullSettings, type PasteDiagnosticReport } from "../../bridge";
import { Icons } from "../../components/Icons";
import { SettingsRow } from "../../components/SettingsLayout";
import { byPlatform, localizeCopy } from "../../platform";
import { useSurfaceVisible } from "../../visibility";
import { errorText, type UpdateSettings } from "./useFullSettings";

// Pieces every Settings page uses: a switch row bound to one setting, a select,
// the error banner, and the mic and paste checks.

/** A switch row bound to one boolean setting. */
export function ToggleRow({
  s,
  k,
  title,
  description,
  update,
  disabled,
  id,
}: {
  s: FullSettings | null;
  k: keyof FullSettings;
  title: string;
  description?: ReactNode;
  update: UpdateSettings;
  disabled?: boolean;
  id?: string;
}) {
  return (
    <SettingsRow title={title} description={description} id={id}>
      <Switch.Root
        className="sw"
        checked={Boolean(s?.[k])}
        disabled={!s || disabled}
        onCheckedChange={(v) => void update({ [k]: v })}
        aria-label={title}
      >
        <Switch.Thumb className="sw-th" />
      </Switch.Root>
    </SettingsRow>
  );
}

/** A native select in the Settings style. */
export function SettingsSelect({
  label,
  value,
  disabled,
  onChange,
  children,
}: {
  label: string;
  value: string;
  disabled?: boolean;
  onChange: (next: string) => void;
  children: ReactNode;
}) {
  return (
    <span className="set-select-wrap">
      <select className="set-select" aria-label={label} disabled={disabled} value={value} onChange={(e) => onChange(e.target.value)}>
        {children}
      </select>
      <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
    </span>
  );
}

/** The red banner under a page header, with Retry. */
export function SettingsError({ error, onRetry }: { error: string | null; onRetry: () => void }) {
  if (!error) return null;
  return (
    <div className="scr-err" role="alert">
      <span>{error}</span>
      <button className="btn g sm" type="button" onClick={onRetry}>Retry</button>
    </div>
  );
}

// ── mic and paste checks ───────────────────────────────────────────────────

/** What the mic test monitor reports, in words. */
const MIC_STATUS: Record<string, { text: string; ok: boolean }> = {
  pickingUpAudio: { text: "Hearing you", ok: true },
  noSignal: { text: "No sound yet. Speak, or check the microphone.", ok: false },
  permissionRequired: { text: "Microphone access is off in System Settings.", ok: false },
  unavailable: { text: "This microphone isn’t available right now.", ok: false },
};
const MIC_SEGMENTS = 24;

export const micStatusOk = (status?: string) => Boolean(status && MIC_STATUS[status]?.ok);

/** Live mic level as a row of segments, with the monitor's status in plain words. */
export function MicCheck({ level, status }: { level: number; status?: string }) {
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
export function PasteResult({ report }: { report: PasteDiagnosticReport }) {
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

/** The live mic test. Stops itself when the page unmounts (switching pages or leaving Settings). */
export function useMicTest(onError: (message: string) => void) {
  const surfaceVisible = useSurfaceVisible();
  const [testing, setTesting] = useState(false);
  const [level, setLevel] = useState<{ level: number; status: string } | null>(null);
  const testingRef = useRef(false);

  useEffect(() => onPush((e) => {
    if (e.name === "mic.testLevel" && testingRef.current) setLevel(e.payload);
  }), []);

  useEffect(() => {
    if (!surfaceVisible && testingRef.current) {
      testingRef.current = false;
      setTesting(false);
      setLevel(null);
    }
  }, [surfaceVisible]);

  const stop = useCallback(() => {
    if (!testingRef.current) return;
    testingRef.current = false;
    setTesting(false);
    setLevel(null);
    call("mic.testStop").catch(() => undefined);
  }, []);

  const start = useCallback(() => {
    if (testingRef.current) return;
    testingRef.current = true;
    setTesting(true);
    void call("mic.testStart").catch((e) => {
      testingRef.current = false;
      setTesting(false);
      onError(errorText(e));
    });
  }, [onError]);

  // Leaving the page never leaves the microphone open.
  useEffect(() => () => {
    if (testingRef.current) call("mic.testStop").catch(() => undefined);
    testingRef.current = false;
  }, []);

  return { testing, level, start, stop, toggle: () => (testingRef.current ? stop() : start()) };
}
