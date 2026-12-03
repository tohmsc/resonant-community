import { Fragment } from "react";
import "./keys.css";
import { isWindowsPlatform } from "../platform";

// Physical-looking keycaps for every shortcut in the app. One parser turns
// whatever label Settings sends ("⌃ Control", "FN / Globe", "⌥R", "Right Cmd",
// "Space", "F5") into a key, and one component draws it, so a chord reads the
// same in a settings card, an empty state, or the Voice Commands hero.
//
// Keys are drawn the way the keyboard under the user's hands prints them:
// Mac keys carry the glyph top-right and the word bottom-left ("⌃ / control");
// PC keys print the word alone ("Ctrl", "Alt", "Win").

export type Platform = "mac" | "pc";

export type KeyId = "fn" | "control" | "option" | "command" | "shift" | "space" | "other";

export interface KeySpec {
  id: KeyId;
  /** Which side of the keyboard, when the label names one ("Right Option", "⌥R"). */
  side?: "left" | "right";
  /** Text for keys we don't model as modifiers: "F5", "Return", "Z". */
  text?: string;
}

const MODIFIER_ALIASES: Record<string, KeyId> = {
  fn: "fn", globe: "fn", "fn / globe": "fn", "fn/globe": "fn", "fn (globe)": "fn",
  control: "control", ctrl: "control", "⌃": "control",
  option: "option", opt: "option", alt: "option", "⌥": "option",
  command: "command", cmd: "command", "⌘": "command",
  shift: "shift", "⇧": "shift",
  space: "space", spacebar: "space", "space bar": "space",
};

const GLYPH_FOR: Record<string, KeyId> = { "⌃": "control", "⌥": "option", "⌘": "command", "⇧": "shift" };

/** Parse a shortcut label from Settings into a key. Unknown labels pass through as text. */
export function keySpec(label: string): KeySpec {
  const raw = label.trim();
  // "⌥R" / "⌘L": glyph plus a side letter, the compact form trigger keycaps use.
  const compact = /^([⌃⌥⌘⇧])\s*([LR])$/i.exec(raw);
  if (compact) return { id: GLYPH_FOR[compact[1]], side: compact[2].toUpperCase() === "R" ? "right" : "left" };

  let rest = raw.toLowerCase();
  let side: KeySpec["side"];
  const sided = /^(left|right)\s+(.+)$/.exec(rest);
  if (sided) { side = sided[1] as "left" | "right"; rest = sided[2]; }
  // "⌃ Control" → "control"; a lone glyph ("⌃") stays as is for the alias table.
  const stripped = rest.replace(/^[⌃⌥⌘⇧]\s*/, "").trim() || rest;
  const id = MODIFIER_ALIASES[stripped];
  if (id) return side ? { id, side } : { id };
  return { id: "other", text: raw };
}

const MAC: Record<Exclude<KeyId, "other">, { glyph?: string; word: string; name: string }> = {
  fn: { word: "fn", name: "fn" },
  control: { glyph: "⌃", word: "control", name: "Control" },
  option: { glyph: "⌥", word: "option", name: "Option" },
  command: { glyph: "⌘", word: "command", name: "Command" },
  shift: { glyph: "⇧", word: "shift", name: "Shift" },
  space: { word: "space", name: "Space" },
};

const PC: Record<Exclude<KeyId, "other">, string> = {
  fn: "Fn", control: "Ctrl", option: "Alt", command: "Win", shift: "Shift", space: "Space",
};

/** Spoken/accessible name for a key: "Right Option", "Control", "F5". */
export function keyName(k: KeySpec, platform: Platform = currentPlatform()): string {
  if (k.id === "other") return k.text ?? "";
  const base = platform === "mac" ? MAC[k.id].name : PC[k.id];
  return k.side ? `${k.side === "left" ? "Left" : "Right"} ${base}` : base;
}

/** Spoken list of a chord's keys: "fn and Control", "fn, Control and Space". */
export function chordName(keys: string[], platform: Platform = currentPlatform()): string {
  const names = keys.map((k) => keyName(keySpec(k), platform));
  return names.length < 2 ? names.join("") : `${names.slice(0, -1).join(", ")} and ${names[names.length - 1]}`;
}

/** The app ships on macOS; anything that doesn't say Mac (a browser preview on
 *  Windows, say) gets PC legends so the keys match the keyboard in front of you. */
export function currentPlatform(): Platform {
  // The Windows host marks the page (html.platform-win); trust that first.
  if (isWindowsPlatform()) return "pc";
  if (typeof navigator === "undefined") return "mac";
  const hint = (navigator as Navigator & { userAgentData?: { platform?: string } }).userAgentData?.platform
    || navigator.platform || navigator.userAgent;
  return /mac|iphone|ipad/i.test(hint) ? "mac" : "pc";
}

/** fn's globe, drawn small so it sits in the corner of the cap like the real one. */
function Globe() {
  return (
    <svg viewBox="0 0 12 12" width="9" height="9" fill="none" stroke="currentColor" strokeWidth="1" aria-hidden="true">
      <circle cx="6" cy="6" r="4.75" />
      <path d="M1.25 6h9.5M6 1.25c1.4 1.3 2 2.9 2 4.75s-.6 3.45-2 4.75M6 1.25C4.6 2.55 4 4.15 4 6s.6 3.45 2 4.75" />
    </svg>
  );
}

export type KeySize = "inline" | "md";

export function Keycap({ k, size = "md", platform = currentPlatform(), on = false, width, compact = false }: {
  k: KeySpec; size?: KeySize; platform?: Platform; on?: boolean;
  /** Mac modifiers as their glyph alone ("⌘"), as in menus. Inline size only. */
  compact?: boolean;
  /** Fixed width in px, for the keyboard drawing. Chord keys size to their legend. */
  width?: number;
}) {
  const inline = size === "inline";
  // A full-size cap has room for a small "L"/"R" in its corner; an inline cap
  // spells the side out instead ("right option") so it never crowds the word.
  const sideWord = k.side ? `${k.side} ` : "";
  const sideMark = k.side && !inline ? (k.side === "left" ? "L" : "R") : null;
  const spokenSide = sideMark ? <span className="sr-only">{sideWord}</span> : null;
  let face;
  if (k.id === "other") {
    face = <span className="key-word key-center">{k.text}</span>;
  } else if (platform === "pc") {
    const word = inline ? `${k.side ? (k.side === "left" ? "Left " : "Right ") : ""}${PC[k.id]}` : PC[k.id];
    face = (
      <>
        {spokenSide}
        {sideMark && <span className="key-top" aria-hidden="true"><span className="key-side">{sideMark}</span></span>}
        <span className={"key-word" + (sideMark ? "" : " key-center")}>{word}</span>
      </>
    );
  } else if (k.id === "space") {
    face = <span className="key-word key-center key-quiet">space</span>;
  } else if (compact && inline && MAC[k.id].glyph) {
    face = <><span className="key-glyph" aria-hidden="true">{MAC[k.id].glyph}</span><span className="sr-only">{sideWord}{MAC[k.id].name}</span></>;
  } else {
    const m = MAC[k.id];
    face = (
      <>
        {spokenSide}
        <span className="key-top" aria-hidden="true">
          {sideMark && <span className="key-side">{sideMark}</span>}
          {k.id === "fn" ? <Globe /> : <span className="key-glyph">{m.glyph}</span>}
        </span>
        <span className="key-word">{inline ? sideWord + m.word : m.word}</span>
      </>
    );
  }
  return (
    <kbd className="key" data-size={size} data-id={k.id} data-platform={platform} data-on={on || undefined}
      style={width ? { width, minWidth: width } : undefined}>
      {face}
    </kbd>
  );
}

/** A chord: "Hold [fn] + [control]". `keys` are labels straight from Settings. */
export function Keys({ keys, verb, size = "md", platform, className, compact }: {
  keys: string[]; verb?: string | null; size?: KeySize; platform?: Platform; className?: string; compact?: boolean;
}) {
  const p = platform ?? currentPlatform();
  const specs = keys.map(keySpec);
  return (
    <span className={"keys" + (className ? ` ${className}` : "")} data-size={size} data-compact={compact || undefined}>
      {verb && <span className="keys-verb">{verb}</span>}
      {specs.map((k, i) => (
        <Fragment key={i}>
          {i > 0 && <span className="keys-plus"><span aria-hidden="true">+</span><span className="sr-only"> plus </span></span>}
          <Keycap k={k} size={size} platform={p} compact={compact} />
        </Fragment>
      ))}
    </span>
  );
}

// ── Keyboard corner ───────────────────────────────────────────────────────────
// The bottom-left of a Mac keyboard, where fn, control, option and command live,
// with the chord's keys pressed in. Shown only when every key in the chord is on
// this corner, so we never draw a map that points at the wrong place.

type CornerKey = { id: KeyId; text?: string; u: number };
const letters = (t: string): CornerKey[] => [...t].map((text) => ({ id: "other", text, u: 1 }));
// Three rows from the bottom up, in Mac key units. The top row is only a sliver;
// the panel clips it and the right edge, so it reads as one corner of a board.
const word = (text: string, u: number): CornerKey => ({ id: "other", text, u });
// The right-hand modifiers are drawn as plain legends, so pressing "shift" in a
// chord lights the left shift only, the one next to the corner.
const CORNER: CornerKey[][] = [
  [word("caps lock", 1.8), ...letters("ASDFGHJKL;'"), word("return", 1.8)],
  [{ id: "shift", u: 2.35 }, ...letters("ZXCVBNM,./"), word("shift", 2.35)],
  [{ id: "fn", u: 1 }, { id: "control", u: 1 }, { id: "option", u: 1 }, { id: "command", u: 1.3 }, { id: "space", u: 5.6 }, word("command", 1.3), word("option", 1)],
];
const UNIT = 52; // px per key unit; wide enough that "control" sits inside its cap with room to spare
const GAP = 6;
const widthOf = (u: number) => Math.round(u * UNIT + (u - 1) * GAP);

/** Can this chord be shown on the bottom-left corner? Right-side keys and keys
 *  like F5 can't, so the caller falls back to keycaps alone. */
export function fitsCorner(keys: string[]): boolean {
  return keys.length > 0 && keys.map(keySpec).every((k) => k.id !== "other" && k.side !== "right");
}

export function KeyboardCorner({ keys }: { keys: string[] }) {
  const pressed = new Set(keys.map(keySpec).map((k) => k.id));
  return (
    <figure className="kb-panel" role="img" aria-label={`Keyboard drawing, bottom-left corner, with ${chordName(keys, "mac")} highlighted.`}>
      <div className="kb-deck">
        {CORNER.map((row, r) => (
          <div className="kb-row" key={r}>
            {row.map((c, i) => (
              <Keycap key={i} k={c.id === "other" ? { id: "other", text: c.text } : { id: c.id }} platform="mac"
                on={pressed.has(c.id)} width={widthOf(c.u)} />
            ))}
          </div>
        ))}
      </div>
    </figure>
  );
}
