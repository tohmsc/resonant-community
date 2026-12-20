import { useRef, useState } from "react";
import type { KeyboardEvent, RefObject } from "react";
import { Popover } from "@base-ui/react/popover";
import { Icons } from "./Icons";
import { isWindowsPlatform } from "../platform";

/** Byte cap matches the native store; fits multi-skin-tone ZWJ sequences (35 bytes) with headroom. */
const MAX_EMOJI_BYTES = 40;
const KEYCAP_RE = /^[#*0-9]️?⃣$/u;
const FLAG_RE = /^\p{Regional_Indicator}{2}$/u;
const LEADING_EMOJI_RE = /^(?!\p{ASCII})(?!\p{Regional_Indicator})(?!\p{Emoji_Modifier})\p{Emoji}/u;
const graphemes = typeof Intl.Segmenter === "function" ? new Intl.Segmenter(undefined, { granularity: "grapheme" }) : null;
const utf8 = new TextEncoder();

function firstGrapheme(text: string): string {
  if (graphemes) {
    for (const part of graphemes.segment(text)) return part.segment;
    return "";
  }
  const first = text.codePointAt(0);
  return first === undefined ? "" : String.fromCodePoint(first);
}

/** True where native persistence supports project folder emojis (macOS and Windows). */
export function supportsProjectEmoji(): boolean {
  return true;
}

function isEmojiCluster(cluster: string): boolean {
  if (cluster.includes("\u20E3")) return KEYCAP_RE.test(cluster);
  return FLAG_RE.test(cluster) || LEADING_EMOJI_RE.test(cluster);
}

/** Reduces typed or pasted text to one emoji grapheme (ZWJ sequences, flags, keycaps included), or null for plain text. */
export function normalizeFolderEmoji(raw: string | null | undefined): string | null {
  const text = (raw ?? "").trim();
  if (!text) return null;
  const cluster = firstGrapheme(text);
  if (!cluster || utf8.encode(cluster).length > MAX_EMOJI_BYTES) return null;
  return isEmojiCluster(cluster) ? cluster : null;
}

/** One-click presets for work projects. Kept free of sparkle and star motifs by repo rule. */
export const CURATED_FOLDER_EMOJIS: readonly string[] = [
  "💼", "🚀", "🎯", "🧠", "💬", "🤝", "📈",
  "🛠️", "🧪", "📝", "🧭", "🔥", "💡", "⚡", "📌",
  "🏢", "👥", "📞", "📅", "🎨", "🔒", "🌱", "🏆",
];

const GRID_COLUMNS = 8;
/** Cell 0 is the default folder icon; the presets follow. */
const GRID_CELLS = CURATED_FOLDER_EMOJIS.length + 1;

export type FolderGlyphSize = "sm" | "md" | "lg";

/** A project's emoji when supported and set, otherwise the monochrome folder icon. */
export function FolderGlyph({ emoji, size = "sm" }: { emoji?: string | null; size?: FolderGlyphSize }) {
  const normalized = supportsProjectEmoji() ? normalizeFolderEmoji(emoji) : null;
  if (!normalized) return <Icons.folder />;
  return <span className={`fe-glyph fe-${size}`} aria-hidden="true">{normalized}</span>;
}

function gridRowUp(index: number, count: number, columns: number): number {
  if (index - columns >= 0) return index - columns;
  const lastRowStart = Math.floor((count - 1) / columns) * columns;
  return Math.min(lastRowStart + index, count - 1);
}

const GRID_MOVES: Record<string, (index: number, count: number, columns: number) => number> = {
  ArrowRight: (index, count) => (index + 1) % count,
  ArrowLeft: (index, count) => (index - 1 + count) % count,
  ArrowDown: (index, count, columns) => (index + columns < count ? index + columns : index % columns),
  ArrowUp: gridRowUp,
  Home: () => 0,
  End: (_index, count) => count - 1,
};

/** Index the grid moves to for a navigation key, or null when the key is not a grid key. */
export function nextGridIndex(key: string, index: number, count = GRID_CELLS, columns = GRID_COLUMNS): number | null {
  const move = Object.hasOwn(GRID_MOVES, key) ? GRID_MOVES[key] : undefined;
  return move ? move(index, count, columns) : null;
}

/** Default icon plus curated presets in one roving-tabindex grid, and a field that takes any typed or pasted emoji. */
export function FolderEmojiPicker({ value, onChange, inputRef }: {
  value?: string | null;
  onChange: (emoji: string | null) => unknown;
  inputRef?: RefObject<HTMLInputElement | null>;
}) {
  const [draft, setDraft] = useState("");
  const current = normalizeFolderEmoji(value);
  const selectedIndex = current === null ? 0 : CURATED_FOLDER_EMOJIS.indexOf(current) + 1;
  const [focusIndex, setFocusIndex] = useState(selectedIndex);
  const cells = useRef<(HTMLButtonElement | null)[]>([]);
  const invalid = draft.trim() !== "" && normalizeFolderEmoji(draft) === null;
  const shortcut = isWindowsPlatform() ? "Win+." : "⌃⌘Space";
  const take = (text: string) => {
    const next = normalizeFolderEmoji(text);
    if (next) {
      setDraft("");
      void onChange(next);
    } else {
      setDraft(text);
    }
  };
  const onGridKeyDown = (e: KeyboardEvent<HTMLDivElement>) => {
    const next = nextGridIndex(e.key, focusIndex);
    if (next === null) return;
    e.preventDefault();
    setFocusIndex(next);
    cells.current[next]?.focus();
  };
  const cellProps = (index: number) => ({
    ref: (el: HTMLButtonElement | null) => { cells.current[index] = el; },
    className: "fe-opt",
    tabIndex: index === focusIndex ? 0 : -1,
    onFocus: () => setFocusIndex(index),
  });
  return (
    <div className="fe-picker">
      <div className="fe-grid" role="group" aria-label="Suggested emoji" onKeyDown={onGridKeyDown}>
        <button
          type="button"
          {...cellProps(0)}
          aria-pressed={current === null}
          aria-label="Default folder icon"
          data-tip="Default folder icon"
          onClick={() => { void onChange(null); }}
        >
          <Icons.folder />
        </button>
        {CURATED_FOLDER_EMOJIS.map((e, i) => (
          <button key={e} type="button" {...cellProps(i + 1)} aria-pressed={current === e} onClick={() => { void onChange(e); }}>
            {e}
          </button>
        ))}
      </div>
      <input
        ref={inputRef}
        className="fe-input"
        value={draft}
        onChange={(e) => take(e.target.value)}
        placeholder="Any emoji"
        aria-label="Custom emoji"
        aria-invalid={invalid}
        spellCheck={false}
        autoComplete="off"
        data-tip={`Type or paste any emoji. ${shortcut} opens the emoji picker`}
      />
    </div>
  );
}

/** A glyph button that opens the picker in a popover and closes once persistence succeeds. */
export function FolderEmojiButton({ value, onChange, label, tip = "Change emoji", className = "fe-btn", size = "md", finalFocus }: {
  value?: string | null;
  onChange: (emoji: string | null) => unknown;
  label: string;
  tip?: string;
  className?: string;
  size?: FolderGlyphSize;
  finalFocus?: RefObject<HTMLElement | null>;
}) {
  const [open, setOpen] = useState(false);
  const inputRef = useRef<HTMLInputElement>(null);
  const savingRef = useRef(false);
  const pick = async (emoji: string | null) => {
    if (savingRef.current) return;
    savingRef.current = true;
    try {
      await onChange(emoji);
      setOpen(false);
    } catch {
      // Caller surfaces the persistence failure; keep the picker open.
    } finally {
      savingRef.current = false;
    }
  };
  return (
    <Popover.Root open={open} onOpenChange={setOpen}>
      <Popover.Trigger type="button" className={className} aria-label={label} data-tip={open ? undefined : tip}>
        <FolderGlyph emoji={value} size={size} />
      </Popover.Trigger>
      <Popover.Portal>
        <Popover.Positioner side="bottom" align="start" sideOffset={6} collisionPadding={8}>
          <Popover.Popup className="org-pop fe-pop" aria-label="Project emoji" initialFocus={inputRef} finalFocus={finalFocus}>
            <FolderEmojiPicker value={value} onChange={pick} inputRef={inputRef} />
          </Popover.Popup>
        </Popover.Positioner>
      </Popover.Portal>
    </Popover.Root>
  );
}
