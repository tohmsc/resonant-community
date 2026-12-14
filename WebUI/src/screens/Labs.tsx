import { Switch } from "@base-ui/react/switch";
import type { FullSettings } from "../bridge";
import { Icons } from "../components/Icons";
import { SettingsRow, SettingsSection } from "../components/SettingsLayout";
import type { SettingsPage, SettingsView } from "../settingsNav";
import { isWindowsPlatform } from "../platform";
import "../screens.css";

export type LabsFlag =
  | "labsAllIndicatorsEnabled"
  | "glassPillClearGlass"
  | "glassCircleEnabled"
  | "liveFieldStreamingEnabled"
  | "labsMeetingTagsEnabled"
  | "labsSmartAutoStopEnabled";

/** The beta flags, in the order Labs lists them. */
export const LABS_FLAGS: readonly { key: LabsFlag; title: string; description: string; windows?: boolean; windowsDescription?: string }[] = [
  {
    key: "labsAllIndicatorsEnabled",
    title: "Additional indicators",
    description: "Unlock all nine dictation indicators (Top Notch/Bar, Glass Orb, Caret Dot, Bezel Slit, and more), classic Bottom Pill layouts, and the Top Notch meeting indicator in Indicator.",
    windows: true,
  },
  {
    key: "glassPillClearGlass",
    title: "Clear glass pill",
    description: "Uses clear refractive glass with adaptive ink for the dictation pill and hover menus instead of dark glass.",
  },
  {
    key: "glassCircleEnabled", windows: true,
    title: "Glass Circle",
    description: "Shrinks the Glass Pill to a single circle you can drag anywhere on screen. Live words, models, microphones and meetings come out of it. Reset its position from the menu bar.",
    windowsDescription: "Shrinks the Glass Pill to a single circle you can drag anywhere on screen. Live words, models, microphones and meetings come out of it. Reset its position from the tray icon’s Dictation indicator menu.",
  },
  {
    key: "liveFieldStreamingEnabled",
    title: "Type live into the text field",
    description: "Types words into the focused text field as you speak and cleans them up when you finish. In apps that don’t allow this, words appear next to the cursor.",
  },
  {
    key: "labsMeetingTagsEnabled", windows: true,
    title: "Meeting tags",
    description: "Show #tags and tag controls on meetings and in the organize menu.",
  },
  {
    key: "labsSmartAutoStopEnabled", windows: true,
    title: "Smart meeting auto-stop",
    description: "Uses per-app microphone and audio-output detection, speech-gated silence tracking, and reason-aware countdowns to stop recordings cleanly without being tripped by other computer audio.",
  },
];

/** One line on what Labs shares right now, for the foot of the Labs section. */
export function labsTelemetryLine(s: Pick<FullSettings, "hipaaMode" | "analyticsEnabled" | "extendedTelemetryEnabled"> | null): { badge: string; text: string; on: boolean } {
  const hipaa = Boolean(s?.hipaaMode);
  const analyticsOff = s?.analyticsEnabled === false;
  const on = Boolean(s?.extendedTelemetryEnabled) && !hipaa && !analyticsOff;
  if (hipaa) return { badge: "Blocked by HIPAA", text: "Labs telemetry is off: HIPAA Mode keeps all telemetry off.", on };
  if (analyticsOff) return { badge: "Paused", text: "Labs telemetry is paused while Help improve Resonant is off.", on };
  if (on) return { badge: "On", text: "Labs telemetry is on: anonymous flag and indicator usage, never your words or audio.", on };
  return { badge: "Off", text: "Labs telemetry is off. Turning on a flag turns it on; your words and audio are never shared.", on };
}

/** General › Advanced › Labs: beta flags, and one line on the telemetry they share. */
export function LabsSection({
  s,
  onUpdate,
  onNavigate,
}: {
  s: FullSettings | null;
  onUpdate: (patch: Partial<Record<string, boolean | number | string | string[] | null>>) => Promise<void>;
  onNavigate?: (page: SettingsPage | SettingsView, anchor?: string | null) => void;
}) {
  const onWindows = isWindowsPlatform();
  const tel = labsTelemetryLine(s);
  const visibleFlags = onWindows ? LABS_FLAGS.filter((f) => f.windows) : LABS_FLAGS;

  return (
    <SettingsSection
      id="sec-labs"
      title="Labs"
      description="Beta features that may change or be removed. All are off by default."
      action={
        <span className={"set-badge" + (tel.on ? " on" : "")}>
          <span className="set-dot" aria-hidden="true" />
          {tel.badge}
        </span>
      }
    >
      {visibleFlags.length === 0 ? (
        <SettingsRow title="No beta flags on Windows right now" description="Every indicator style is already available in Indicator.">
          <button type="button" className="btn s sm" onClick={() => onNavigate?.("indicators")}>
            Open Indicator
            <Icons.chev />
          </button>
        </SettingsRow>
      ) : (
        visibleFlags.map((f) => (
          <SettingsRow
            key={f.key}
            title={
              <span className="labs-title">
                <span>{f.title}</span>
                <span className="mdl-tag beta">Beta</span>
              </span>
            }
            description={(onWindows && f.windowsDescription) || f.description}
          >
            <Switch.Root
              className="sw"
              checked={Boolean(s?.[f.key])}
              disabled={!s}
              onCheckedChange={(v) => void onUpdate({ [f.key]: v })}
              aria-label={f.title}
            >
              <Switch.Thumb className="sw-th" />
            </Switch.Root>
          </SettingsRow>
        ))
      )}
      <SettingsRow title="Labs telemetry" description={tel.text} id="sec-labs-telemetry">
        <button type="button" className="btn g sm" onClick={() => onNavigate?.("privacy", "sec-telemetry")}>
          Privacy › Telemetry
          <Icons.chev />
        </button>
      </SettingsRow>
    </SettingsSection>
  );
}
