import { useEffect, useState } from "react";
import { onPush, type FullSettings } from "./bridge";
import { keyName, keySpec } from "./components/Keys";
import { isWindowsPlatform } from "./platform";

// The user's real trigger key and shortcut chords, read from Settings so copy
// like "Hold fn + ⇧ Shift" never hardcodes a key the user has changed.

export interface HotkeyInfo {
  /** Key cap for the trigger, e.g. "fn", "⌥R", "F5". */
  trigger: string;
  /** "Hold" or "Tap". */
  verb: "Hold" | "Tap";
  /** Keys for the voice-command chord, e.g. ["fn", "⇧ Shift"]. */
  commandKeys: string[];
  /** Keys for the memo chord, e.g. ["fn", "⌃ Control"]. */
  memoKeys: string[];
  /** The voice-command chord is on. Assumed on until Settings says otherwise. */
  commandEnabled: boolean;
  /** Key cap for the trigger as the shortcut legend draws it ("FN"), matching the chords. */
  triggerKey: string;
  /** The trigger is the fn (Globe) key, at the bottom-left beside Control and Shift. */
  isFn: boolean;
  /** Keys for the hands-free memo chord, e.g. ["fn", "⌃ Control", "Space"]. */
  memoLockKeys: string[];
  /** False when Control is a trigger key: the native hotkey manager then ignores
   *  Control for memos, so the memo chord can't be pressed (HotkeyManager
   *  `isControlConfiguredAsTrigger`). */
  memoAvailable: boolean;
}

/** Left/Right Control as custom triggers (key codes 59 and 62). */
const CONTROL_TRIGGERS = new Set(["custom:59", "custom:62"]);

/** "fn (Globe)" → "fn": a key cap shows the key, not its description. */
export const shortKey = (label: string) => label.replace(/\s*\(.*\)\s*$/, "").trim() || label;

/** Key names as the keyboard in front of the user prints them. On Windows a
 *  trigger label the native side words the Mac way ("Right Option", "⌥R",
 *  "fn (Globe)", "⌃ Control") reads as the PC key ("Right Alt", "Fn", "Ctrl");
 *  PC labels ("Caps Lock", "Right Ctrl", "F5") pass through. Mac: unchanged. */
export function displayKeyLabel(label: string): string {
  if (!isWindowsPlatform()) return label;
  const k = keySpec(shortKey(label));
  if (k.id === "other") {
    return (k.text ?? label)
      .replace(/\bCommand\b|\bCmd\b|⌘/g, "Win")
      .replace(/\bOption\b|⌥/g, "Alt")
      .replace(/\bControl\b|⌃/g, "Ctrl")
      .replace(/⇧/g, "Shift")
      .replace(/\breturn\b/gi, "Enter");
  }
  return keyName(k, "pc");
}

export function hotkeyInfo(s: Pick<FullSettings, "hotkeyTrigger" | "hotkeyTriggerLabel" | "hotkeyMode" | "hotkeyShortcutsLegend" | "hotkeyAlternateTriggers" | "aiCommandsEnabled"> | null | undefined): HotkeyInfo {
  const trigger = s ? shortKey(s.hotkeyTriggerLabel?.trim() || s.hotkeyTrigger || "fn") : "fn";
  const legend = s?.hotkeyShortcutsLegend ?? [];
  // The legend's trigger cap is the native short name, which drops the side for
  // some keys (Right Option is sent as "Option"). When it's the same key as the
  // trigger but sideless, use the trigger's own label so the side survives.
  const triggerSpec = keySpec(trigger);
  const sided = (keys: string[]) => {
    const first = keys[0] ? keySpec(keys[0]) : null;
    return first && triggerSpec.side && !first.side && first.id === triggerSpec.id ? [trigger, ...keys.slice(1)] : keys;
  };
  const row = (id: string) => {
    const keys = legend.find((r) => r.id === id)?.keys;
    return keys ? sided(keys) : undefined;
  };
  const memoKeys = row("memo") ?? [trigger, "⌃ Control"];
  const triggers = [s?.hotkeyTrigger, ...(s?.hotkeyAlternateTriggers ?? [])];
  return {
    trigger,
    verb: s?.hotkeyMode === "toggle" ? "Tap" : "Hold",
    commandKeys: row("command") ?? [trigger, "⇧ Shift"],
    memoKeys,
    memoLockKeys: row("memo-lock") ?? [...memoKeys, "Space"],
    memoAvailable: !triggers.some((t) => t && CONTROL_TRIGGERS.has(t)),
    commandEnabled: s?.aiCommandsEnabled !== false && (legend.length === 0 || row("command") !== undefined),
    triggerKey: row("dictate")?.[0] ?? trigger,
    isFn: (s?.hotkeyTrigger ?? "fn") === "fn",
  };
}

import { fetchFullSettings, invalidateFullSettingsCache, settingsCacheAgeMs } from "./settingsCache";

let cached: HotkeyInfo | null = null;
let cachedTransport: unknown = undefined;

function currentHotkeyTransport(): unknown {
  return typeof window !== "undefined" ? window.webkit?.messageHandlers?.resonant ?? null : null;
}

/** Live hotkey info; refreshes when Settings changes. */
export function useHotkeyInfo(): HotkeyInfo {
  const [info, setInfo] = useState<HotkeyInfo>(() =>
    currentHotkeyTransport() === cachedTransport && cached ? cached : hotkeyInfo(null),
  );
  useEffect(() => {
    let live = true;
    const t = currentHotkeyTransport();
    if (t !== cachedTransport) {
      cachedTransport = t;
      cached = null;
    }
    const load = (force = false) =>
      fetchFullSettings({ force })
        .then((s) => {
          cachedTransport = currentHotkeyTransport();
          cached = hotkeyInfo(s);
          if (live) setInfo(cached);
        })
        .catch(() => undefined);
    void load(false);
    const off = onPush((e) => {
      if (e.name === "nav.open" || e.name === "onboarding.changed") void load(true);
    });
    const onSettingsChanged = () => void load(true);
    const onFocus = () => {
      if (settingsCacheAgeMs() < 30_000) return;
      void load(true);
    };
    addEventListener("focus", onFocus);
    addEventListener("resonant:settings-changed", onSettingsChanged);
    return () => {
      live = false;
      off();
      removeEventListener("focus", onFocus);
      removeEventListener("resonant:settings-changed", onSettingsChanged);
    };
  }, []);
  return info;
}

/** Tell live readers (status tooltip, Commands copy) that settings changed. */
export function announceSettingsChanged() {
  invalidateFullSettingsCache();
  dispatchEvent(new Event("resonant:settings-changed"));
}
