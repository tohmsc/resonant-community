import { useCallback, useEffect, useRef, useState, type CSSProperties, type KeyboardEvent, type ReactNode } from "react";
import { call, type DictationIndicatorStyle, type FullSettings, type MeetingIndicatorStyle } from "../bridge";
import { ModelMakerLogo, inferMaker } from "../components/BrandLogos";
import { Icons } from "../components/Icons";
import { Keys } from "../components/Keys";
import { announceSettingsChanged, hotkeyInfo } from "../hotkeys";
import { shortMicName } from "../micLabel";
import {
  WINGS,
  WING_LABEL,
  applyKeyAction,
  currentExhibit,
  exhibitAnnouncement,
  exhibitsIn,
  glassOnlyPlacard,
  goToExhibit,
  initialMuseumState,
  micTipEdge,
  museumKeyAction,
  placardFor,
  stepExhibit,
  switchWing,
  wrapIndex,
  type MuseumState,
  type TipEdge,
  type Wing,
} from "../indicatorMuseum";
import {
  BottomPillOptions,
  DictationWireframe,
  GLASS_ORB_SIZES,
  GLASS_ORB_TINTS,
  GlassOrbOptionsPanel,
  indicatorStylePatch,
  resolvedIndicatorStyle,
  resolvedOrbOptions,
  resolvedPillLayout,
  type OptionsPatch,
} from "./DictationIndicatorPicker";
import { MeetingWireframe, resolvedMeetingIndicatorStyle } from "./MeetingIndicatorPicker";
import { SettingsHead } from "./Settings";
import { SettingsSection } from "../components/SettingsLayout";
import { byPlatform, isWindowsPlatform, localizeCopy } from "../platform";
import "./indicator-museum.css";

/** Placard copy on Windows: the Dock is the taskbar, the menu bar is the tray. Mac: unchanged. */
const placardText = (t: string) => !isWindowsPlatform() ? t : localizeCopy(t).replace(/\bthe Dock\b/g, "the taskbar");

// Settings › Indicators. One lit display case at a time: a live preview on a
// drawn Mac desktop, a placard, and "Use this". Step with the arrows, ← / →,
// or the thumbnail rail. Two wings, each with its own indicator in use.

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

let cachedLensUrl: string | null | undefined;
/** Generates a cached Snell's Law convex bezel displacement map PNG for SVG backdrop lensing. */
function getLiquidGlassLensUrl(): string | null {
  if (cachedLensUrl !== undefined) return cachedLensUrl;
  if (typeof document === "undefined") return (cachedLensUrl = null);
  try {
    const size = 128;
    const canvas = document.createElement("canvas");
    canvas.width = size;
    canvas.height = size;
    const ctx = canvas.getContext?.("2d");
    if (!ctx) return (cachedLensUrl = null);
    const img = ctx.createImageData(size, size);
    const data = img.data;
    const eta = 1 / 1.52;
    const half = size * 0.5;
    for (let y = 0; y < size; y++) {
      for (let x = 0; x < size; x++) {
        const nx = (x + 0.5 - half) / half;
        const ny = (y + 0.5 - half) / half;
        const r = Math.hypot(nx, ny);
        const idx = (y * size + x) * 4;
        if (r >= 0.995 || r < 1e-4) {
          data[idx] = 128;
          data[idx + 1] = 128;
          data[idx + 2] = 128;
          data[idx + 3] = 255;
          continue;
        }
        const z = Math.sqrt(Math.max(0.01, 1 - r * r * r * r));
        const slope = (2 * r * r * r) / Math.max(0.12, z);
        const ux = nx / r;
        const uy = ny / r;
        const lenN = Math.hypot(slope, 1);
        const normX = (ux * slope) / lenN;
        const normY = (uy * slope) / lenN;
        const normZ = 1 / lenN;
        const k = Math.sqrt(Math.max(0, 1 - eta * eta * (1 - normZ * normZ)));
        const factor = eta * normZ - k;
        const rx = factor * normX;
        const ry = factor * normY;
        const edgeFade = Math.min(1, (1 - r) * 8);
        data[idx] = Math.max(0, Math.min(255, Math.round(128 + (rx / 0.55) * 127 * edgeFade)));
        data[idx + 1] = Math.max(0, Math.min(255, Math.round(128 + (ry / 0.55) * 127 * edgeFade)));
        data[idx + 2] = 128;
        data[idx + 3] = 255;
      }
    }
    ctx.putImageData(img, 0, 0);
    cachedLensUrl = canvas.toDataURL("image/png");
  } catch {
    cachedLensUrl = null;
  }
  return cachedLensUrl;
}

function prefersReducedMotion(): boolean {
  return typeof matchMedia === "function" && matchMedia("(prefers-reduced-motion: reduce)").matches;
}

function useReducedMotion(): boolean {
  const [reduce, setReduce] = useState(prefersReducedMotion);
  useEffect(() => {
    if (typeof matchMedia !== "function") return;
    const mq = matchMedia("(prefers-reduced-motion: reduce)");
    const on = () => setReduce(mq.matches);
    mq.addEventListener?.("change", on);
    return () => mq.removeEventListener?.("change", on);
  }, []);
  return reduce;
}

/** A simulated voice: bursts of syllables with pauses between phrases, written
 *  straight to `--lvl` (0–1) on the stage so nothing re-renders per frame. */
function useVoiceLevel(ref: React.RefObject<HTMLElement | null>, reduce: boolean) {
  useEffect(() => {
    const el = ref.current;
    if (!el) return;
    if (reduce || typeof requestAnimationFrame !== "function") {
      el.style.setProperty("--lvl", "0.4");
      return;
    }
    let raf = 0;
    let smooth = 0;
    const t0 = performance.now();
    const frame = (now: number) => {
      const t = (now - t0) / 1000;
      const phrase = t % 4.2; // speak ~3.2 s, breathe ~1 s
      const speaking = phrase < 3.2 ? Math.min(1, phrase * 4, (3.2 - phrase) * 4) : 0;
      const syllables = 0.55 + 0.45 * Math.sin(t * 9.1) * Math.sin(t * 3.7 + 1.3);
      const target = Math.max(0.04, speaking * (0.35 + 0.65 * Math.abs(syllables)));
      smooth += (target - smooth) * 0.22;
      el.style.setProperty("--lvl", smooth.toFixed(3));
      raf = requestAnimationFrame(frame);
    };
    raf = requestAnimationFrame(frame);
    return () => cancelAnimationFrame(raf);
  }, [ref, reduce]);
}

const PHRASE = "Let’s move the launch review to Thursday and send Sara the notes";

/** The words of `PHRASE` arriving as if spoken, looping. All of it at once under reduced motion. */
function useSpokenWords(reduce: boolean): string {
  const words = PHRASE.split(" ");
  const [count, setCount] = useState(reduce ? words.length : 3);
  useEffect(() => {
    if (reduce) {
      setCount(words.length);
      return;
    }
    const id = window.setInterval(() => setCount((c) => (c >= words.length + 4 ? 2 : c + 1)), 320);
    return () => window.clearInterval(id);
  }, [reduce, words.length]);
  return words.slice(0, Math.min(count, words.length)).join(" ");
}

/* ── pieces of the drawn desktop ────────────────────────────────────────── */

function MicGlyph() {
  return (
    <svg className="mu-mic" viewBox="0 0 10 12" aria-hidden="true" focusable="false">
      <rect x="3" y="0.5" width="4" height="7" rx="2" fill="currentColor" />
      <path d="M1.2 5.6a3.8 3.8 0 0 0 7.6 0M5 9.4V11.5" fill="none" stroke="currentColor" strokeWidth="1.2" strokeLinecap="round" />
    </svg>
  );
}

interface MicPreview {
  name: string;
  reason: string;
  fallback: boolean;
}

/** The HUD tooltip the Mac app shows for the mic: on hover (instantly, by CSS), or pinned while there's a problem. */
function MicTip({ mic, edge, pinned, align }: { mic: MicPreview; edge: TipEdge; pinned: boolean; align?: "start" | "end" }) {
  return (
    <span className="mu-hud" data-edge={edge} data-align={align} data-pinned={pinned || undefined} aria-hidden="true">
      <b>{mic.name}</b>
      <span className={mic.fallback ? "warn" : undefined}>{mic.reason}</span>
    </span>
  );
}

/** The mic chip inside the notch or pill: a glyph, plus the short name when `named`. */
function MicChip({ mic, named, edge = "below" }: { mic: MicPreview; named: boolean; edge?: TipEdge }) {
  return (
    <span className="mu-chip mu-tip-host" data-fallback={mic.fallback || undefined}>
      <MicGlyph />
      {mic.fallback && <span className="mu-chip-warn" />}
      {named && <span className="mu-chip-name">{shortMicName(mic.name, 18)}</span>}
      <MicTip mic={mic} edge={edge} pinned={false} />
    </span>
  );
}

function MenuBar({ app, items, glyph }: { app: string; items: string[]; glyph?: ReactNode }) {
  return (
    <div className="mu-menubar" aria-hidden="true">
      <span className="mu-mb-apple" />
      <b>{app}</b>
      {items.map((i) => <span key={i} className="mu-mb-item">{i}</span>)}
      <span className="mu-mb-spacer" />
      {glyph ?? <span className="mu-mb-icon mu-mb-resonant" />}
      <span className="mu-mb-icon" />
      <span className="mu-mb-icon wide" />
      <span className="mu-mb-clock">Tue 9:41</span>
    </div>
  );
}

function Dock() {
  return (
    <div className="mu-dock" aria-hidden="true">
      {["a", "b", "c", "d", "e", "f", "g"].map((k) => <span key={k} className={`mu-app mu-app-${k}`} />)}
    </div>
  );
}

function NotesWindow({ caret, pip }: { caret?: ReactNode; pip?: ReactNode }) {
  return (
    <div className="mu-window" aria-hidden="true">
      <div className="mu-titlebar">
        <span className="mu-light r" /><span className="mu-light y" /><span className="mu-light g" />
        <span className="mu-win-title">Launch notes</span>
        {pip}
      </div>
      <div className="mu-doc">
        <p className="mu-doc-h">Launch review</p>
        <p>Beta feedback is in. Onboarding drop-off sits at the microphone step.</p>
        <p>
          Next: ship the level meter, then{caret ? " " : ""}
          {caret}
        </p>
      </div>
    </div>
  );
}

function CallWindow() {
  const people: [string, string][] = [["SM", "a"], ["NK", "b"], ["You", "c"], ["JL", "d"]];
  return (
    <div className="mu-window mu-call" aria-hidden="true">
      <div className="mu-titlebar">
        <span className="mu-light r" /><span className="mu-light y" /><span className="mu-light g" />
        <span className="mu-win-title">Weekly sync</span>
      </div>
      <div className="mu-call-grid">
        {people.map(([n, c]) => (
          <span key={n} className={`mu-face mu-face-${c}`}><span>{n}</span></span>
        ))}
      </div>
    </div>
  );
}

/* ── one exhibit on the stage ───────────────────────────────────────────── */

/** The colour loud bars pick up at their tips; same values as `SpeechModelVendor.accent` in Swift. */
const GLASS_PILL_ACCENT: Record<string, string> = {
  nvidia: "#8fd400",
  cohere: "#ff7759",
  qwen: "#9a96ff",
  fluid: "#38bdf8",
};
/** The same on clear glass by day, deep enough to read on it (`SpeechModelVendor.lightGlassAccentHex`). */
const GLASS_PILL_ACCENT_LIGHT: Record<string, string> = {
  nvidia: "#558a00",
  cohere: "#e05436",
  qwen: "#6258e0",
  fluid: "#0284c7",
};

/** Bar `i` of 15: the middle reaches highest, with a little unevenness so it reads as a voice. */
const glassBarReach = (i: number) =>
  (0.25 + 0.75 * Math.exp(-(((i - 7) / 4.4) ** 2))) * (0.62 + 0.38 * Math.abs(Math.sin(i * 2.1)));

/** The Bottom Pill's Glass layout: maker logo, waveform, mic. `clear` is the clear glass beta. */
function GlassPill({ maker, mic, clear = false }: { maker: string | null; mic: MicPreview; clear?: boolean }) {
  const style = {
    "--gp-accent": (maker && GLASS_PILL_ACCENT[maker]) || "#fff",
    "--gp-accent-dark": (maker && GLASS_PILL_ACCENT[maker]) || "#ee6a3a",
    "--gp-accent-light": (maker && GLASS_PILL_ACCENT_LIGHT[maker]) || "#d95324",
  } as CSSProperties;
  return (
    <div className={`mu-pill mu-pill-glass${clear ? " clear" : ""}`} style={style}>
      <span className="mu-gp-disc" data-maker={maker ?? undefined}>
        {maker ? <ModelMakerLogo maker={maker} size={13} /> : <span className="mu-gp-nomark" />}
      </span>
      <span className="mu-gp-bars">
        {Array.from({ length: 15 }, (_, i) => <i key={i} style={{ "--k": glassBarReach(i).toFixed(3) } as CSSProperties} />)}
      </span>
      <span className="mu-gp-slot mu-tip-host" data-fallback={mic.fallback || undefined}>
        <MicGlyph />
        <MicTip mic={mic} edge="above" pinned={false} />
      </span>
    </div>
  );
}

function DictationScene({ id, s, mic, problem, words, maker }: {
  id: DictationIndicatorStyle; s: FullSettings | null; mic: MicPreview; problem: boolean; words: string; maker: string | null;
}) {
  const hasNotch = s?.hasHardwareNotch === true;
  const hk = hotkeyInfo(s);
  const key = hk.triggerKey;
  const pinned = problem && id !== "notch" && id !== "bottomPill";
  const tip = (edge: TipEdge, align?: "start" | "end") => <MicTip mic={mic} edge={edge} pinned={pinned} align={align} />;

  let indicator: ReactNode = null;
  let caret: ReactNode = <span className="mu-caret" />;
  let pip: ReactNode = null;
  let glyph: ReactNode = undefined;

  switch (id) {
    case "notch":
      indicator = (
        <div className={`mu-notch-live ${hasNotch ? "" : "no-notch"}`}>
          <div className="mu-notch-top">
            <span className="mu-orb-mini" />
            <span className="mu-bars">{[0, 1, 2, 3, 4].map((i) => <i key={i} style={{ "--i": i } as CSSProperties} />)}</span>
          </div>
          <div className="mu-notch-drop">
            <p className="mu-words">{words}</p>
            <div className="mu-meta">
              <span className="mu-hold">Holding <Keys keys={[key]} size="inline" /></span>
              <MicChip mic={mic} named={problem} edge="below" />
            </div>
          </div>
        </div>
      );
      break;
    case "bottomPill": {
      const layout = resolvedPillLayout(s);
      const named = layout === "classic" || (layout === "compact" && problem);
      indicator = layout === "glass" ? <GlassPill maker={maker} mic={mic} clear={s?.glassPillClearGlass === true} /> : (
        <div className={`mu-pill mu-pill-${layout}`}>
          <span className="mu-orb-mini" />
          {layout === "classic" && (
            <span className="mu-pill-rows">
              <span className="mu-pill-words">{words}</span>
              <span className="mu-pill-meta">
                <span className="mu-hold">Hold <Keys keys={[key]} size="inline" /> to talk</span>
                <MicChip mic={mic} named edge="above" />
              </span>
            </span>
          )}
          {layout === "compact" && (
            <>
              <span className="mu-pill-words one">{words}</span>
              <MicChip mic={mic} named={named} edge="above" />
            </>
          )}
          {layout === "minimal" && <MicChip mic={mic} named={false} edge="above" />}
          <span className="mu-pill-time">0:12</span>
        </div>
      );
      break;
    }
    case "glassOrb": {
      const o = resolvedOrbOptions(s);
      const diameter = GLASS_ORB_SIZES.find((g) => g.id === o.size)?.diameter ?? 32;
      const tint = GLASS_ORB_TINTS.find((t) => t.id === o.tint)?.color ?? null;
      const lensUrl = getLiquidGlassLensUrl();
      const supportsUrlBackdrop = Boolean(
        lensUrl && typeof CSS !== "undefined" && CSS.supports?.("backdrop-filter", "url(#mu-liquid-glass-lens)"),
      );
      const style = {
        "--d": diameter,
        "--x": o.x,
        "--y": o.y,
        "--tint": tint ?? "transparent",
        "--rest": o.opacity,
      } as CSSProperties;
      indicator = (
        <>
          {supportsUrlBackdrop && lensUrl && (
            <svg width="0" height="0" className="mu-glass-defs" aria-hidden="true">
              <defs>
                <filter id="mu-liquid-glass-lens" x="0%" y="0%" width="100%" height="100%" colorInterpolationFilters="sRGB">
                  <feImage href={lensUrl} x="0" y="0" width="100%" height="100%" preserveAspectRatio="none" result="map" />
                  <feDisplacementMap in="SourceGraphic" in2="map" scale="14" xChannelSelector="R" yChannelSelector="G" />
                </filter>
              </defs>
            </svg>
          )}
          <span className={`mu-glass mu-tip-host ${tint ? "tinted" : ""} ${supportsUrlBackdrop ? "has-lens" : ""}`} style={style}>
            <span className="mu-glass-fluid" aria-hidden="true">
              <i className="a" />
              <i className="b" />
              <span className="mu-glass-caustic" />
              <span className="mu-glass-spec" />
            </span>
            <span className="mu-glass-core" />
            {/* Near a side, an above/below tip lines up with the orb's outer edge instead of running off screen. */}
            {tip(micTipEdge("glassOrb", o), o.x <= 0.15 ? "start" : o.x >= 0.85 ? "end" : undefined)}
          </span>
        </>
      );
      break;
    }
    case "caretDot":
      caret = (
        <span className="mu-caret-wrap">
          <span className="mu-caret" />
          <span className="mu-dot mu-tip-host">{tip("above")}</span>
        </span>
      );
      break;
    case "bezelSlit":
      indicator = <span className="mu-slit mu-tip-host">{tip("above")}</span>;
      break;
    case "menuBarGlyph":
      glyph = (
        <span className="mu-mb-glyph mu-tip-host">
          <span className="mu-aperture">
            {[0, 1, 2, 3, 4, 5, 6, 7].map((i) => <i key={i} style={{ "--a": `${i * 45}deg` } as CSSProperties} />)}
            <b />
          </span>
          <span className="mu-ticks">{[0, 1, 2, 3].map((i) => <i key={i} style={{ "--i": i } as CSSProperties} />)}</span>
          {tip("below")}
        </span>
      );
      break;
    case "leftMarginSliver":
      indicator = (
        <span className="mu-sliver mu-tip-host">
          <span className="mu-sliver-stop" />
          {tip("right")}
        </span>
      );
      break;
    case "cornerChamfer":
      indicator = <span className="mu-chamfer mu-tip-host">{tip("above", "start")}</span>;
      break;
    case "windowCornerPip":
      pip = <span className="mu-pip mu-tip-host">{tip("below")}</span>;
      break;
  }

  return (
    <>
      <MenuBar app="Notes" items={["File", "Edit", "Format", "View", "Window"]} glyph={glyph} />
      {hasNotch && <span className="mu-hw-notch" aria-hidden="true" />}
      <NotesWindow caret={caret} pip={pip} />
      <Dock />
      <div className="mu-layer" aria-hidden="true">{indicator}</div>
    </>
  );
}

function MeetingScene({ id, s, mic, glass }: { id: MeetingIndicatorStyle; s: FullSettings | null; mic: MicPreview; glass?: boolean }) {
  const hasNotch = s?.hasHardwareNotch === true;
  const label = shortMicName(mic.name) ?? "Mic";
  return (
    <>
      <MenuBar app="Zoom" items={["Meeting", "Edit", "View", "Window"]} />
      {hasNotch && <span className="mu-hw-notch" aria-hidden="true" />}
      <CallWindow />
      <Dock />
      <div className="mu-layer" aria-hidden="true">
        {glass ? (
          <span className="mu-pill mu-pill-glass mu-gtab">
            <span className="mu-gp-disc"><span className="mu-rec" /></span>
            <span className="mu-gp-bars">
              {Array.from({ length: 15 }, (_, i) => (
                <i key={i} data-voice={i % 5 < 3 ? "me" : "them"} style={{ "--k": glassBarReach(i).toFixed(3) } as CSSProperties} />
              ))}
            </span>
            <b className="mu-time">12:04</b>
            <span className="mu-gp-disc mu-gtab-stop"><i /></span>
          </span>
        ) : id === "screenEdge" ? (
          <span className="mu-edge">
            <span className="mu-edge-tab"><span className="mu-rec" /></span>
            <span className="mu-edge-card">
              <span className="mu-edge-row"><span className="mu-rec" /><b className="mu-time">12:04</b></span>
              <span className="mu-edge-row mu-edge-mic"><MicGlyph />{label}</span>
              <span className="mu-edge-stop">Stop</span>
            </span>
          </span>
        ) : (
          <span className={`mu-ears ${hasNotch ? "" : "no-notch"}`}>
            <span className="mu-ear l"><span className="mu-rec" /><b className="mu-time">12:04</b></span>
            {hasNotch && <span className="mu-ear-gap" />}
            <span className="mu-ear r"><MicGlyph />{label}</span>
          </span>
        )}
      </div>
    </>
  );
}

/* ── the museum ─────────────────────────────────────────────────────────── */

export function IndicatorsScreen({ onBack, initialAnchor }: { onBack?: () => void; initialAnchor?: string | null }) {
  const [s, setS] = useState<FullSettings | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [state, setState] = useState<MuseumState>(() => initialMuseumState({}, initialAnchor));
  const [dir, setDir] = useState<1 | -1>(1);
  const [problem, setProblem] = useState(false);
  const [announce, setAnnounce] = useState("");
  // Who made the speech model in use: the Glass pill shows their logo.
  const [maker, setMaker] = useState<string | null>(null);
  useEffect(() => {
    let live = true;
    call("models.list")
      .then((m) => {
        const active = m.dictation.find((d) => d.isActive) ?? m.dictation.find((d) => d.id === m.activeDictationModelId);
        if (live && active) setMaker(active.maker || inferMaker(active.id, active.displayName));
      })
      .catch(() => {});
    return () => { live = false; };
  }, []);
  const moved = useRef(false);
  const stageRef = useRef<HTMLDivElement>(null);
  const updateSeq = useRef(0);
  const reduce = useReducedMotion();
  const words = useSpokenWords(reduce);
  useVoiceLevel(stageRef, reduce);

  const load = useCallback(() => {
    return call("settings.full")
      .then((res) => {
        setS(res);
        setError(null);
        return res;
      })
      .catch((e) => {
        setError(errorText(e));
        return null;
      });
  }, []);

  // Open on what's in use (or the exhibit a link names) once Settings answers,
  // unless you've already started walking.
  useEffect(() => {
    void load().then((res) => {
      if (!res || moved.current) return;
      setState(initialMuseumState(
        { dictation: resolvedIndicatorStyle(res), meetings: resolvedMeetingIndicatorStyle(res) },
        initialAnchor,
      ));
    });
  }, [load, initialAnchor]);

  const update = useCallback(async (patch: Partial<FullSettings>) => {
    const seq = ++updateSeq.current;
    setError(null);
    setS((prev) => (prev ? { ...prev, ...patch } : prev));
    try {
      const next = await call("settings.update", { patch: patch as Record<string, boolean | number | string | null> });
      if (seq === updateSeq.current) setS(next);
      announceSettingsChanged();
    } catch (e) {
      if (seq === updateSeq.current) {
        setError(errorText(e));
        void load();
      }
    }
  }, [load]);

  const hasNotch = s?.hasHardwareNotch === true;
  const inUse: Record<Wing, string> = {
    dictation: resolvedIndicatorStyle(s),
    meetings: resolvedMeetingIndicatorStyle(s),
  };
  const wing = state.wing;
  // This version offers one indicator per wing: the Glass pill and its meeting tab.
  // The others are parked in code, so there is nothing to step through or pick.
  const glassOnly = !isWindowsPlatform() && s?.glassOnlyIndicators === true;
  const list = glassOnly ? [wing === "dictation" ? "bottomPill" : "screenEdge"] : exhibitsIn(wing);
  const index = glassOnly ? 0 : wrapIndex(state.index[wing], list.length);
  const id = glassOnly ? list[0] : currentExhibit(state);
  const placard = glassOnly ? glassOnlyPlacard(wing) : placardFor(wing, id, hasNotch);
  const current = id === inUse[wing];
  const nameAt = (i: number) => placardFor(wing, list[wrapIndex(i, list.length)], hasNotch).name;

  const fallbackDefaultMic = byPlatform("MacBook Pro Microphone", "PC Microphone");
  const fallbackAltMic = byPlatform("AirPods Pro", "Bluetooth Headset");
  const selectedMic = s?.availableMics.find((m) => m.uid === s.inputDeviceUID)?.name
    ?? s?.availableMics[0]?.name ?? fallbackDefaultMic;
  const mic: MicPreview = problem
    ? {
        name: selectedMic === fallbackDefaultMic ? fallbackAltMic : fallbackDefaultMic,
        reason: `Fallback (${selectedMic} unavailable)`,
        fallback: true,
      }
    : { name: selectedMic, reason: s?.inputDeviceUID ? "Selected in Settings" : "System default", fallback: false };

  const go = (next: MuseumState, d: 1 | -1) => {
    moved.current = true;
    setDir(d);
    setState(next);
    setAnnounce(exhibitAnnouncement(next, inUse, hasNotch));
  };

  const onKeyDown = (e: KeyboardEvent<HTMLElement>) => {
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    const t = e.target as HTMLElement;
    const action = museumKeyAction(e.key, {
      tagName: t.tagName,
      role: t.getAttribute("role"),
      type: t.getAttribute("type"),
      isContentEditable: t.isContentEditable,
    });
    if (!action || glassOnly) return;
    e.preventDefault();
    const next = applyKeyAction(state, action);
    go(next, action.type === "step" ? action.delta : action.index === "first" ? -1 : 1);
  };

  const use = () => {
    if (current || !s) return;
    if (wing === "dictation") void update(indicatorStylePatch(id as DictationIndicatorStyle));
    else void update({ meetingIndicatorStyle: id as MeetingIndicatorStyle });
    setAnnounce(`${placard.name} is now in use for ${WING_LABEL[wing].toLowerCase()}.`);
  };

  const controls = glassOnly ? null :
    wing === "dictation" && id === "bottomPill" ? (
      <BottomPillOptions layout={resolvedPillLayout(s)} disabled={!s} onChange={(p: OptionsPatch) => void update(p)} />
    ) : wing === "dictation" && id === "glassOrb" ? (
      <GlassOrbOptionsPanel options={resolvedOrbOptions(s)} disabled={!s} onChange={(p: OptionsPatch) => void update(p)} />
    ) : null;

  const notchHiddenNote = wing === "meetings" && id === "notch" && s?.notchHidden === true
    ? "The notch overlay is hidden in General, so meetings show on the screen edge until you turn it back on."
    : null;

  return (
    <section className="col set-page mu" onKeyDown={onKeyDown}>
      <SettingsHead
        title="Indicators"
        sub={glassOnly
          ? "How Resonant shows it’s listening."
          : "How Resonant shows it’s listening. Step through each one, see it live, and pick the one you want."}
        onBack={onBack}
      />
      {error && <div className="set-warn" role="alert">{error}</div>}

      <SettingsSection bare id="sec-gallery" className="mu-stage">
      <div className="mu-wings" role="group" aria-label="Wing">
        {WINGS.map((w) => (
          <button
            key={w}
            type="button"
            className="mu-wing"
            aria-pressed={wing === w}
            onClick={() => wing !== w && go(switchWing(state, w), 1)}
          >
            {w === "dictation" ? <Icons.dictation /> : <Icons.meeting />}
            {WING_LABEL[w]}
            {!glassOnly && <span className="mu-wing-n">{exhibitsIn(w).length}</span>}
          </button>
        ))}
      </div>

      <div
        className="mu-case"
        role="group"
        aria-roledescription={glassOnly ? undefined : "exhibit"}
        aria-label={glassOnly ? placard.name : `${placard.name}, ${index + 1} of ${list.length}`}
        id={`${wing === "dictation" ? "dictation" : "meeting"}-${id}`}
      >
        <div className="mu-vitrine">
          <div
            className="mu-stage"
            ref={stageRef}
            data-wing={wing}
            data-dir={dir}
            data-problem={problem || undefined}
            style={{ "--dir": dir } as CSSProperties}
          >
            <div className="mu-desk" key={`${wing}:${id}`}>
              {wing === "dictation" ? (
                <DictationScene id={id as DictationIndicatorStyle} s={s} mic={mic} problem={problem} words={words} maker={maker} />
              ) : (
                <MeetingScene id={id as MeetingIndicatorStyle} s={s} mic={mic} glass={glassOnly} />
              )}
            </div>
            <span className="mu-spot" aria-hidden="true" />
          </div>
          {!glassOnly && <button
            type="button"
            className="mu-arrow prev"
            aria-label={`Previous: ${nameAt(index - 1)}`}
            data-tip={`${nameAt(index - 1)} (←)`}
            onClick={() => go(stepExhibit(state, -1), -1)}
          >
            <Icons.back />
          </button>}
          {!glassOnly && <button
            type="button"
            className="mu-arrow next"
            aria-label={`Next: ${nameAt(index + 1)}`}
            data-tip={`${nameAt(index + 1)} (→)`}
            onClick={() => go(stepExhibit(state, 1), 1)}
          >
            <Icons.chev />
          </button>}
        </div>

        <div className="mu-placard" key={`p:${wing}:${id}`}>
          <div className="mu-placard-head">
            <div className="mu-placard-title">
              {!glassOnly && <span className="eyebrow">
                No. <span className="mu-num">{String(index + 1).padStart(2, "0")}</span> of {String(list.length).padStart(2, "0")} · {WING_LABEL[wing]} wing
              </span>}
              <h2>{placard.name}</h2>
              <p className="mu-line">{placardText(placard.line)}</p>
            </div>
            {!glassOnly && <button
              type="button"
              className={`btn sm mu-use ${current ? "s in-use" : "p"}`}
              aria-pressed={current}
              aria-disabled={current || !s || undefined}
              onClick={use}
            >
              {current ? <><Icons.check />In use</> : "Use this"}
            </button>}
          </div>

          <dl className="mu-facts">
            <div><dt>Size</dt><dd>{placardText(placard.size)}</dd></div>
            <div><dt>Appears</dt><dd>{placardText(placard.where)}</dd></div>
            <div><dt>Best for</dt><dd>{placard.bestFor}</dd></div>
            <div><dt>Microphone</dt><dd>{placard.mic}</dd></div>
          </dl>

          {wing === "dictation" && (
            <div className="mu-preview-row">
              <span className="mu-preview-label" id="mu-preview-mic">Preview the mic</span>
              <div className="set-seg" role="group" aria-labelledby="mu-preview-mic">
                <button type="button" className="set-seg-btn" aria-pressed={!problem} onClick={() => setProblem(false)}>Working</button>
                <button type="button" className="set-seg-btn" aria-pressed={problem} onClick={() => setProblem(true)}>Fallback mic</button>
              </div>
            </div>
          )}

          {controls && <div className="mu-controls">{controls}</div>}
          {(placard.note || notchHiddenNote) && (
            <p className="mu-note">{notchHiddenNote ?? placard.note}</p>
          )}
        </div>
      </div>
      </SettingsSection>

      {!glassOnly && <SettingsSection bare title="All indicators" description="Every indicator in this wing. Pick one to see it on the stage.">
      <div className="mu-rail" role="group" aria-label={`All ${WING_LABEL[wing].toLowerCase()} indicators`}>
        {list.map((x, i) => {
          const name = placardFor(wing, x, hasNotch).name;
          const used = x === inUse[wing];
          return (
            <button
              key={x}
              type="button"
              className="mu-thumb"
              aria-current={i === index ? "true" : undefined}
              aria-label={used ? `${name}, in use` : name}
              data-tip={used ? `${name} · in use` : name}
              onClick={() => i !== index && go(goToExhibit(state, i), i < index ? -1 : 1)}
            >
              {wing === "dictation" ? (
                <DictationWireframe id={x as DictationIndicatorStyle} notch={hasNotch} />
              ) : (
                <MeetingWireframe id={x as MeetingIndicatorStyle} notch={hasNotch} />
              )}
              {used && <span className="mu-thumb-used" aria-hidden="true"><Icons.check /></span>}
            </button>
          );
        })}
      </div>
      <p className="mu-hint">Use ← and → to walk the wing.</p>
      </SettingsSection>}

      <p className="sr-only" aria-live="polite" aria-atomic="true">{announce}</p>
    </section>
  );
}
