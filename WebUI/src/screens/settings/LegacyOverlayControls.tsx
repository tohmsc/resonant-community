import { Switch } from "@base-ui/react/switch";
import type { FullSettings } from "../../bridge";
import { SettingsRow, SettingsSection } from "../../components/SettingsLayout";
import { byPlatform } from "../../platform";

type Patch = Partial<FullSettings>;

/** Indicator › Advanced: the classic notch overlay and orb colour. They only do
 *  anything with Labs › Additional indicators on, so Indicator shows them only then. */
export function LegacyOverlayControls({ s, onUpdate }: { s: FullSettings | null; onUpdate: (patch: Patch) => void }) {
  const toggle = (key: "notchHidden" | "notchIdleVisible" | "recoverableDictationIssueNoticesEnabled", title: string, description: string) => (
    <SettingsRow title={title} description={description}>
      <Switch.Root className="sw" checked={Boolean(s?.[key])} disabled={!s} onCheckedChange={(v) => onUpdate({ [key]: v })} aria-label={title}>
        <Switch.Thumb className="sw-th" />
      </Switch.Root>
    </SettingsRow>
  );
  return (
    <SettingsSection id="sec-overlay" title={byPlatform("Notch & overlay", "Overlay")} description="For the classic indicators from Labs.">
      {toggle("notchHidden", byPlatform("Hide notch indicator", "Hide top overlay"), "Hide the pill at the top of the screen while idle.")}
      {toggle("notchIdleVisible", "Show indicator when idle", byPlatform("Keep a quiet presence at the notch even when not recording.", "Keep a quiet presence at the top of the screen even when not recording."))}
      <SettingsRow title="Overlay style" description="Minimal stays compact; Expanded shows a live transcript preview.">
        <div className="set-seg" role="group" aria-label="Overlay style">
          <button type="button" className="set-seg-btn" aria-pressed={(s?.overlayMode ?? "notch") === "notch"} disabled={!s} onClick={() => onUpdate({ overlayMode: "notch" })}>Minimal</button>
          <button type="button" className="set-seg-btn" aria-pressed={s?.overlayMode === "panel"} disabled={!s} onClick={() => onUpdate({ overlayMode: "panel" })}>Expanded</button>
        </div>
      </SettingsRow>
      {toggle("recoverableDictationIssueNoticesEnabled", "Show recoverable issue notices", "Alert when dictation recovers from short audio or accessibility interruptions.")}
      <SettingsRow
        title={byPlatform("Notch orb color", "Orb color")}
        description={s?.currentLevelName
          ? `Level ${s.currentLevelNumber ?? 1} (${s.currentLevelName}) — ${s.totalWords?.toLocaleString() ?? 0} words`
          : "Unlock additional colors as you dictate more words."}
      >
        <span className="wr-link-acts">
          <span className="set-orbs" role="radiogroup" aria-label={byPlatform("Notch orb hue", "Orb hue")}>
            {(s?.levelColors ?? []).map((c) => {
              const active = Math.abs((s?.dictationOrbHue ?? s?.defaultOrbHue ?? 0.6) - c.hue) < 0.015;
              return (
                <button
                  key={c.index}
                  type="button"
                  role="radio"
                  className={`set-orb ${active ? "on" : ""} ${!c.unlocked ? "locked" : ""}`}
                  style={{ background: c.hex }}
                  data-tip={c.unlocked ? `${c.name} (${c.abbreviation})` : `${c.name}, unlocks at ${c.minWords.toLocaleString()} words`}
                  aria-label={c.name}
                  aria-checked={active}
                  disabled={!c.unlocked}
                  onClick={() => onUpdate({ dictationOrbHue: c.hue })}
                >
                  {!c.unlocked && <span className="set-orb-lock">•</span>}
                </button>
              );
            })}
          </span>
          <button type="button" className="btn g sm" disabled={!s} onClick={() => onUpdate({ dictationOrbHue: s?.defaultOrbHue ?? 0.6 })}>Reset</button>
        </span>
      </SettingsRow>
    </SettingsSection>
  );
}
