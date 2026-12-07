import { useState } from "react";
import type { FullSettings } from "../bridge";
import { hotkeyInfo } from "../hotkeys";
import { currentPlatform, fitsCorner, KeyboardCorner, Keys, type Platform } from "./Keys";

/** One shortcut the keyboard drawing can light up. */
export interface TriggerChord {
  id: "dictate" | "hands-free" | "memo";
  label: string;
  /** "Hold", "Tap", "Double-tap", or null for a plain chord. */
  verb: string | null;
  keys: string[];
}

type ChordSettings = Pick<
  FullSettings,
  | "hotkeyTrigger"
  | "hotkeyTriggerLabel"
  | "hotkeyMode"
  | "hotkeyShortcutsLegend"
  | "hotkeyAlternateTriggers"
  | "aiCommandsEnabled"
  | "hotkeyHoldLockEnabled"
  | "hotkeyDoubleTapLockEnabled"
>;

/** Dictate, Hands-free and Memo, as the app's own shortcut legend lists them
 *  (with the same defaults when an older build sends no legend). */
export function triggerChords(s: ChordSettings | null | undefined): TriggerChord[] {
  const info = hotkeyInfo(s);
  const toggle = s?.hotkeyMode === "toggle";
  const legend = s?.hotkeyShortcutsLegend ?? [];
  const row = (id: string) => legend.find((r) => r.id === id);
  const key = info.triggerKey;
  const chords: TriggerChord[] = [
    { id: "dictate", label: "Dictate", verb: toggle ? "Tap" : "Hold", keys: [key] },
  ];
  if (!toggle) {
    const space = row("lock-space");
    const double = row("lock-double-tap");
    if (space || (legend.length === 0 && s?.hotkeyHoldLockEnabled !== false)) {
      chords.push({ id: "hands-free", label: "Hands-free", verb: null, keys: [key, "Space"] });
    } else if (double || (legend.length === 0 && s?.hotkeyDoubleTapLockEnabled)) {
      chords.push({ id: "hands-free", label: "Hands-free", verb: "Double-tap", keys: [key] });
    }
  }
  if (info.memoAvailable) chords.push({ id: "memo", label: "Memo", verb: "Hold", keys: info.memoKeys });
  return chords;
}

/** The bottom-left of a Mac keyboard with the shortcut you point at pressed
 *  in. Hover or focus Dictate, Hands-free or Memo to light that chord; the
 *  trigger key shows when you're not pointing at any. A chord the corner
 *  can't show (Right Option, F5, a PC board) is drawn as keycaps alone, so we
 *  never point at the wrong place. */
export function TriggerKeyboard({ chords, platform }: { chords: TriggerChord[]; platform?: Platform }) {
  const [preview, setPreview] = useState<TriggerChord["id"] | null>(null);
  if (chords.length === 0) return null;
  const p = platform ?? currentPlatform();
  const active = chords.find((c) => c.id === preview) ?? chords[0]!;
  const onCorner = p === "mac" && fitsCorner(active.keys);
  return (
    <div className="trig-kb" id="sec-trigger-keyboard" data-on-corner={onCorner || undefined}>
      {onCorner ? (
        <KeyboardCorner keys={active.keys} />
      ) : (
        <div className="trig-kb-caps" role="img" aria-label={`${active.label}: ${active.keys.join(" + ")}`}>
          <Keys keys={active.keys} verb={active.verb} platform={p} />
        </div>
      )}
      <div className="trig-chords" role="group" aria-label="Shortcuts" onMouseLeave={() => setPreview(null)}>
        {chords.map((c) => (
          <button
            key={c.id}
            type="button"
            className="trig-chord"
            data-chord={c.id}
            aria-pressed={c.id === active.id}
            onMouseEnter={() => setPreview(c.id)}
            onFocus={() => setPreview(c.id)}
            onBlur={() => setPreview(null)}
            onClick={() => setPreview(c.id)}
          >
            <span className="trig-chord-label">{c.label}</span>
            <Keys keys={c.keys} verb={c.verb} size="inline" platform={p} />
          </button>
        ))}
      </div>
    </div>
  );
}
