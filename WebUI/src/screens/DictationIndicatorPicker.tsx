import { useRef, type KeyboardEvent } from "react";
import type { BottomPillLayout, DictationIndicatorStyle, FullSettings, GlassOrbSize, GlassOrbTint } from "../bridge";
import { byPlatform } from "../platform";

/** One way of showing that dictation is listening. `size` is the indicator's footprint in points (micro styles only). */
export interface DictationIndicatorOption {
  id: DictationIndicatorStyle;
  label: string;
  subtitle: string;
  size: string | null;
  family: "classic" | "micro";
}

/** Every indicator style, in display order. The notch label is resolved by `dictationIndicatorOptions`. */
export const DICTATION_INDICATOR_OPTIONS: readonly DictationIndicatorOption[] = [
  { id: "notch", label: "Top Notch", subtitle: "Top center", size: null, family: "classic" },
  { id: "bottomPill", label: "Bottom Pill", subtitle: "Bottom center", size: null, family: "classic" },
  { id: "glassOrb", label: "Glass Orb", subtitle: "Floating · drag anywhere", size: "24–44 pt", family: "classic" },
  { id: "caretDot", label: "Caret Dot", subtitle: "Beside active cursor", size: "16×16 pt", family: "micro" },
  { id: "bezelSlit", label: "Bezel Slit", subtitle: "Bottom bezel hairline", size: "68×2.5 pt", family: "micro" },
  { id: "menuBarGlyph", label: "Menu Bar Glyph", subtitle: "Live status bar icon", size: "38×22 pt", family: "micro" },
  { id: "leftMarginSliver", label: "Left Margin Sliver", subtitle: "Left edge · hover lock", size: "4→22×36 pt", family: "micro" },
  { id: "cornerChamfer", label: "Corner Chamfer", subtitle: "Bottom-left corner", size: "22×22 pt", family: "micro" },
  { id: "windowCornerPip", label: "Window Corner Pip", subtitle: "Active window chrome", size: "16×16 pt", family: "micro" },
];

const STYLE_IDS = new Set<string>(DICTATION_INDICATOR_OPTIONS.map((o) => o.id));

/** The options as shown on this device: "Top Notch" only when the display has one, and Windows tray phrasing on PC. */
export function dictationIndicatorOptions(hasHardwareNotch?: boolean): DictationIndicatorOption[] {
  return DICTATION_INDICATOR_OPTIONS.map((o) => {
    if (o.id === "notch") return { ...o, label: hasHardwareNotch === true ? "Top Notch" : "Top Bar" };
    if (o.id === "menuBarGlyph") {
      return {
        ...o,
        label: byPlatform("Menu Bar Glyph", "System Tray Glyph"),
        subtitle: byPlatform("Live status bar icon", "Taskbar tray indicator"),
      };
    }
    return { ...o };
  });
}

/** The style in effect. Older app builds only send `dictationAtBottom`; unknown values fall back the same way. */
export function resolvedIndicatorStyle(
  settings: Partial<Pick<FullSettings, "dictationIndicatorStyle" | "dictationAtBottom">> | null | undefined,
): DictationIndicatorStyle {
  const style = settings?.dictationIndicatorStyle;
  if (typeof style === "string" && STYLE_IDS.has(style)) return style;
  if (typeof settings?.dictationAtBottom === "boolean") {
    return settings.dictationAtBottom ? "bottomPill" : "notch";
  }
  return "bottomPill";
}

/** The settings patch for picking a style; `dictationAtBottom` stays in step for older readers. */
export const indicatorStylePatch = (id: DictationIndicatorStyle) => ({
  dictationIndicatorStyle: id,
  dictationAtBottom: id === "bottomPill",
});

/* ── bottom pill layouts ────────────────────────────────────────────────── */

export interface BottomPillLayoutOption {
  id: BottomPillLayout;
  label: string;
  caption: string;
}

/** Classic first: it is the default (the pill as it has always looked). */
export const BOTTOM_PILL_LAYOUTS: readonly BottomPillLayoutOption[] = [
  { id: "classic", label: "Classic", caption: "Two rows: your words above, how to stop and the mic’s name below." },
  {
    id: "compact",
    label: "Compact",
    caption: "One row. Your words replace the hint as you speak; the mic stays an icon unless there’s a warning.",
  },
  { id: "minimal", label: "Minimal", caption: "Just the orb, the mic icon and the timer. Hover the icon for the mic." },
  {
    id: "glass",
    label: "Glass",
    caption: "Liquid Glass. The logo of who made your speech model, a waveform that follows your voice, and the mic. Hover the logo to switch model, the waveform for your words, the mic to switch mic.",
  },
];

export function resolvedPillLayout(settings: Partial<Pick<FullSettings, "bottomPillLayout">> | null | undefined): BottomPillLayout {
  return BOTTOM_PILL_LAYOUTS.find((o) => o.id === settings?.bottomPillLayout)?.id ?? "classic";
}

/* ── glass orb options ──────────────────────────────────────────────────── */

export const GLASS_ORB_SIZES: readonly { id: GlassOrbSize; label: string; diameter: number }[] = [
  { id: "small", label: "Small", diameter: 24 },
  { id: "medium", label: "Medium", diameter: 32 },
  { id: "large", label: "Large", diameter: 44 },
];

/** Same values as `GlassOrbTint.rgb` in Types.swift; `null` is untinted glass. */
export const GLASS_ORB_TINTS: readonly { id: GlassOrbTint; label: string; color: string | null }[] = [
  { id: "clear", label: "Clear", color: null },
  { id: "blue", label: "Blue", color: "rgb(61 133 255)" },
  { id: "violet", label: "Violet", color: "rgb(140 97 250)" },
  { id: "pink", label: "Pink", color: "rgb(250 92 158)" },
  { id: "amber", label: "Amber", color: "rgb(250 168 41)" },
  { id: "mint", label: "Mint", color: "rgb(51 212 153)" },
  { id: "graphite", label: "Graphite", color: "rgb(92 94 102)" },
];

/** Snap spots, laid out as a 3×3 grid with an empty centre. x/y run 0–1 from the bottom-left. */
export const GLASS_ORB_POSITIONS: readonly ({ id: string; label: string; x: number; y: number } | null)[] = [
  { id: "tl", label: "Top left", x: 0, y: 1 },
  { id: "t", label: "Top center", x: 0.5, y: 1 },
  { id: "tr", label: "Top right", x: 1, y: 1 },
  { id: "l", label: "Left middle", x: 0, y: 0.5 },
  null,
  { id: "r", label: "Right middle", x: 1, y: 0.5 },
  { id: "bl", label: "Bottom left", x: 0, y: 0 },
  { id: "b", label: "Bottom center", x: 0.5, y: 0 },
  { id: "br", label: "Bottom right", x: 1, y: 0 },
];

export const GLASS_ORB_OPACITY_MIN = 0.35;

const clamp01 = (v: unknown, fallback: number) =>
  typeof v === "number" && Number.isFinite(v) ? Math.min(1, Math.max(0, v)) : fallback;

export interface GlassOrbOptions {
  size: GlassOrbSize;
  tint: GlassOrbTint;
  opacity: number;
  x: number;
  y: number;
}

/** The orb options in effect, with the app's defaults and clamps for anything missing or out of range. */
export function resolvedOrbOptions(
  settings:
    | Partial<Pick<FullSettings, "glassOrbSize" | "glassOrbTint" | "glassOrbOpacity" | "glassOrbPositionX" | "glassOrbPositionY">>
    | null
    | undefined,
): GlassOrbOptions {
  const size = GLASS_ORB_SIZES.find((o) => o.id === settings?.glassOrbSize)?.id ?? "medium";
  const tint = GLASS_ORB_TINTS.find((o) => o.id === settings?.glassOrbTint)?.id ?? "clear";
  const opacity = Math.max(GLASS_ORB_OPACITY_MIN, clamp01(settings?.glassOrbOpacity, 1));
  return { size, tint, opacity, x: clamp01(settings?.glassOrbPositionX, 0.5), y: clamp01(settings?.glassOrbPositionY, 0) };
}

/** The snap spot the orb sits on, or null when it was dragged somewhere in between. */
export function activeOrbAnchor(x: number, y: number): string | null {
  const hit = GLASS_ORB_POSITIONS.find((p) => p && Math.abs(p.x - x) < 0.01 && Math.abs(p.y - y) < 0.01);
  return hit ? hit.id : null;
}

/* ── shared roving radio keys ───────────────────────────────────────────── */

function nextRadioIndex(key: string, index: number, last: number): number | null {
  if (key === "ArrowRight" || key === "ArrowDown") return index === last ? 0 : index + 1;
  if (key === "ArrowLeft" || key === "ArrowUp") return index === 0 ? last : index - 1;
  if (key === "Home") return 0;
  if (key === "End") return last;
  return null;
}

function useRadioKeys<T>(items: readonly T[], onSelect: (item: T) => void) {
  const refs = useRef<(HTMLButtonElement | null)[]>([]);
  const onKeyDown = (e: KeyboardEvent<HTMLButtonElement>, index: number) => {
    const next = nextRadioIndex(e.key, index, items.length - 1);
    if (next === null) return;
    e.preventDefault();
    refs.current[next]?.focus();
    onSelect(items[next]);
  };
  const setRef = (index: number) => (el: HTMLButtonElement | null) => {
    refs.current[index] = el;
  };
  return { onKeyDown, setRef };
}

/* ── miniature display wireframes ─────────────────────────────────────────
   64×40 viewBox: a display with a menu bar and one front window. Every
   stroke is 1 device pixel (non-scaling) so the drawing stays crisp at any
   size; colors come from CSS tokens so both themes work. The Indicators
   museum uses them as its thumbnail rail. */

export function DictationWireframe({ id, notch }: { id: DictationIndicatorStyle; notch: boolean }) {
  const caretWindow = id === "caretDot" || id === "windowCornerPip";
  return (
    <svg className="di-art" viewBox="0 0 64 40" aria-hidden="true" focusable="false">
      <rect className="di-screen" x="1.5" y="1.5" width="61" height="37" rx="3" />
      <path className="di-bar" d="M1.5 7V4.5a3 3 0 0 1 3-3h55a3 3 0 0 1 3 3V7z" />
      <line className="di-rule" x1="1.5" y1="7" x2="62.5" y2="7" />
      {/* menu bar items */}
      <rect className="di-dim" x="5" y="3.6" width="3" height="1.4" rx=".7" />
      <rect className="di-dim" x="10" y="3.6" width="6" height="1.4" rx=".7" />
      <rect className="di-dim" x="55" y="3.6" width="4" height="1.4" rx=".7" />

      {/* front window */}
      <g className={caretWindow ? "di-win on" : "di-win"}>
        <rect x="14" y="11" width="34" height="21" rx="2" />
        <line x1="14" y1="15" x2="48" y2="15" />
      </g>
      <circle className="di-dim" cx="16.4" cy="13" r=".7" />
      <circle className="di-dim" cx="18.6" cy="13" r=".7" />
      <circle className="di-dim" cx="20.8" cy="13" r=".7" />
      <rect className="di-dim" x="17.5" y="18.5" width="22" height="1.4" rx=".7" />
      <rect className="di-dim" x="17.5" y="22" width="26" height="1.4" rx=".7" />
      <rect className="di-dim" x="17.5" y="25.5" width="13" height="1.4" rx=".7" />

      {id === "notch" &&
        (notch ? (
          <path className="di-mark" d="M24 1.5h16v3.8a2 2 0 0 1-2 2H26a2 2 0 0 1-2-2z" />
        ) : (
          <rect className="di-mark" x="25" y="8.6" width="14" height="4" rx="2" />
        ))}
      {id === "bottomPill" && <rect className="di-mark" x="25" y="33.4" width="14" height="3.6" rx="1.8" />}
      {id === "glassOrb" && (
        <>
          <circle className="di-ghost" cx="54" cy="31" r="4.2" />
          <circle className="di-mark" cx="54" cy="31" r="2.6" />
        </>
      )}
      {id === "caretDot" && (
        <>
          <line className="di-caret" x1="31.6" y1="24.8" x2="31.6" y2="27.6" />
          <circle className="di-mark" cx="34.6" cy="26.2" r="1.3" />
        </>
      )}
      {id === "bezelSlit" && <rect className="di-mark" x="25" y="37.1" width="14" height=".9" rx=".45" />}
      {id === "menuBarGlyph" && (
        <g className="di-mark">
          <rect x="48.6" y="3.4" width=".9" height="1.8" rx=".45" />
          <rect x="50.2" y="2.7" width=".9" height="3.2" rx=".45" />
          <rect x="51.8" y="3.1" width=".9" height="2.4" rx=".45" />
        </g>
      )}
      {id === "leftMarginSliver" && (
        <>
          <rect className="di-ghost" x="2" y="15" width="6.5" height="11" rx="1.2" />
          <rect className="di-mark" x="2" y="15" width="1.2" height="11" rx=".6" />
        </>
      )}
      {id === "cornerChamfer" && <path className="di-mark" d="M1.5 32.5L7.5 38.5H4.5a3 3 0 0 1-3-3z" />}
      {id === "windowCornerPip" && <circle className="di-mark" cx="45.6" cy="13" r="1.1" />}
    </svg>
  );
}

/* ── sub-options ────────────────────────────────────────────────────────── */

export type OptionsPatch = Partial<
  Pick<
    FullSettings,
    "bottomPillLayout" | "glassOrbSize" | "glassOrbTint" | "glassOrbOpacity" | "glassOrbPositionX" | "glassOrbPositionY"
  >
>;

/** The Bottom Pill's layout choice. The museum's stage draws the pill itself. */
export function BottomPillOptions({
  layout,
  disabled,
  onChange,
}: {
  layout: BottomPillLayout;
  disabled?: boolean;
  onChange: (patch: OptionsPatch) => void;
}) {
  const active = BOTTOM_PILL_LAYOUTS.find((o) => o.id === layout) ?? BOTTOM_PILL_LAYOUTS[0];
  return (
    <div className="di-opts" aria-label="Bottom Pill options" role="group">
      <div className="di-opt-row">
        <span className="di-opt-label" id="di-pill-layout">
          Layout
        </span>
        <div className="set-seg" role="group" aria-labelledby="di-pill-layout">
          {BOTTOM_PILL_LAYOUTS.map((o) => (
            <button
              key={o.id}
              type="button"
              className="set-seg-btn"
              aria-pressed={o.id === layout}
              disabled={disabled}
              onClick={() => o.id !== layout && onChange({ bottomPillLayout: o.id })}
            >
              {o.label}
            </button>
          ))}
        </div>
      </div>
      <p className="di-caption">{active.caption}</p>
    </div>
  );
}

/** The Glass Orb's look and resting spot. The museum's stage draws the orb itself. */
export function GlassOrbOptionsPanel({
  options,
  disabled,
  onChange,
}: {
  options: GlassOrbOptions;
  disabled?: boolean;
  onChange: (patch: OptionsPatch) => void;
}) {
  const tints = useRadioKeys(GLASS_ORB_TINTS, (t) => onChange({ glassOrbTint: t.id }));
  const anchors = GLASS_ORB_POSITIONS.filter((p): p is NonNullable<typeof p> => p !== null);
  const positions = useRadioKeys(anchors, (p) => onChange({ glassOrbPositionX: p.x, glassOrbPositionY: p.y }));
  const activeAnchor = activeOrbAnchor(options.x, options.y);
  const focusAnchor = activeAnchor ?? "b";

  return (
    <div className="di-opts di-orb-opts" role="group" aria-label="Glass Orb options">
      <div className="di-orb-controls">
        <div className="di-opt-row">
          <span className="di-opt-label" id="di-orb-size">
            Size
          </span>
          <div className="set-seg" role="group" aria-labelledby="di-orb-size">
            {GLASS_ORB_SIZES.map((o) => (
              <button
                key={o.id}
                type="button"
                className="set-seg-btn"
                aria-pressed={o.id === options.size}
                disabled={disabled}
                onClick={() => o.id !== options.size && onChange({ glassOrbSize: o.id })}
              >
                {o.label}
              </button>
            ))}
          </div>
        </div>

        <div className="di-opt-row">
          <span className="di-opt-label" id="di-orb-tint">
            Tint
          </span>
          <div className="di-swatches" role="radiogroup" aria-labelledby="di-orb-tint">
            {GLASS_ORB_TINTS.map((t, i) => {
              const checked = t.id === options.tint;
              return (
                <button
                  key={t.id}
                  ref={tints.setRef(i)}
                  type="button"
                  role="radio"
                  className={`di-swatch ${t.color ? "" : "clear"}`}
                  style={t.color ? { background: t.color } : undefined}
                  aria-checked={checked}
                  aria-label={t.label}
                  data-tip={t.label}
                  tabIndex={checked ? 0 : -1}
                  disabled={disabled}
                  onClick={() => onChange({ glassOrbTint: t.id })}
                  onKeyDown={(e) => tints.onKeyDown(e, i)}
                />
              );
            })}
          </div>
        </div>

        <div className="di-opt-row">
          <label className="di-opt-label" htmlFor="di-orb-opacity">
            Opacity
          </label>
          <div className="set-slider-wrap">
            <input
              id="di-orb-opacity"
              className="set-slider"
              type="range"
              min={GLASS_ORB_OPACITY_MIN}
              max={1}
              step={0.05}
              disabled={disabled}
              value={options.opacity}
              onChange={(e) => onChange({ glassOrbOpacity: Number(e.target.value) })}
            />
            <span className="set-slider-val">{Math.round(options.opacity * 100)}%</span>
          </div>
        </div>

        <div className="di-opt-row">
          <span className="di-opt-label" id="di-orb-pos">
            Position
          </span>
          <div className="di-pos" role="radiogroup" aria-labelledby="di-orb-pos">
            {GLASS_ORB_POSITIONS.map((p, cell) => {
              if (!p) return <span key="centre" className="di-pos-gap" />;
              const i = anchors.indexOf(p);
              const checked = p.id === activeAnchor;
              return (
                <button
                  key={p.id}
                  ref={positions.setRef(i)}
                  type="button"
                  role="radio"
                  className="di-pos-btn"
                  aria-checked={checked}
                  aria-label={p.label}
                  data-tip={p.label}
                  data-cell={cell}
                  tabIndex={p.id === focusAnchor ? 0 : -1}
                  disabled={disabled}
                  onClick={() => onChange({ glassOrbPositionX: p.x, glassOrbPositionY: p.y })}
                  onKeyDown={(e) => positions.onKeyDown(e, i)}
                >
                  <span className="di-pos-dot" />
                </button>
              );
            })}
          </div>
        </div>
        <p className="di-caption">
          Drag the orb while you dictate to put it anywhere; it snaps to edges and corners. Click it to go hands-free or stop.
        </p>
      </div>
    </div>
  );
}
