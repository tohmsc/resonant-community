import { useEffect, useId, useRef } from "react";
import { useReducedMotion, useResolvedTheme } from "../indicatorClips";
import { useSurfaceVisible } from "../visibility";

/* ── the Glass Circle on the stage ──────────────────────────────────────────
   Not filmed yet, so it is drawn from the numbers in GlassCircle.swift: a 34 pt
   circle, a 21 pt well, and 18 voice ticks on a 13.75 pt track. The well holds
   the Resonant mark, or the record dot in a call. One SVG unit is one point. */

export type CircleState = "listening" | "hands-free" | "working" | "meeting";

export const GLASS_CIRCLE_STATES: readonly { id: CircleState; label: string; caption: string; alt: string }[] = [
  {
    id: "listening",
    label: "Listening",
    caption: "Hold the key and talk. The ring follows your voice.",
    alt: "The Glass Circle: the Resonant mark in a small glass circle, with a ring of ticks that move with a voice.",
  },
  {
    id: "hands-free",
    label: "Hands-free",
    caption: "Tap the key twice. The closed ring shows it keeps listening.",
    alt: "The Glass Circle hands-free: a thin closed ring joins the moving ticks.",
  },
  {
    id: "working",
    label: "Working",
    caption: "The ring folds into the mark while your words are written.",
    alt: "The Glass Circle working: the ticks are gone and the six dots of the Resonant mark light up in turn.",
  },
  {
    id: "meeting",
    label: "Meeting",
    caption: "In a call it records both sides: orange is you, lilac is them.",
    alt: "The Glass Circle in a meeting: a red record dot inside a ring of ticks that move with both voices.",
  },
];

const TICKS = Array.from({ length: 18 }, (_, i) => i);
const MARKS = [0, 1, 2, 3, 4, 5];
const TRACK = 13.75;
const TICK_MIN = 2;
const TICK_MAX = 5;
const YOU = "rgb(238 106 58)";
const THEM = "rgb(185 164 242)";
/** The moment a still shows (Reduce Motion, and the first frame). */
const STILL_AT = 1.3;

const unit = (v: number) => Math.min(1, Math.max(0, v));

/** Same hash as `GlassPillWaveformModel.character`, so each tick has the app's own temperament. */
function tickCharacter(index: number, salt = 0): number {
  let h = (Math.imul(index + 1, 2654435761) ^ Math.imul(salt, 40503)) >>> 0;
  h = Math.imul(h ^ (h >>> 15), 2246822519) >>> 0;
  h = (h ^ (h >>> 13)) >>> 0;
  return (h % 10000) / 10000;
}

/** A made-up voice: syllables inside phrases, 0…1. */
function voiceLevel(t: number): number {
  const syllable = 0.5 + 0.5 * Math.sin(t * 7.1) * Math.sin(t * 2.3 + 1);
  const phrase = 0.5 + 0.5 * Math.sin(t * 1.3);
  return unit((0.55 + 0.6 * syllable) * (0.5 + 0.75 * phrase));
}

/** `GlassCircleVoiceRingModel.liveTargetLength`: sound enters at the top and runs down both sides. */
function tickLength(i: number, t: number, gain = 1): number {
  const weight = tickCharacter(i);
  const pace = 6 + 7 * tickCharacter(i, 1);
  const phase = 2 * Math.PI * tickCharacter(i, 2);
  const syllable = 0.5 + 0.5 * Math.sin(t * pace + phase) * Math.sin(t * (1.7 + 1.3 * weight) + i * 0.9);
  const texture = 0.14 + 0.86 * (0.45 * weight + 0.55 * syllable);
  const heard = voiceLevel(t - Math.min(i, 18 - i) / 60);
  return TICK_MIN + (TICK_MAX - TICK_MIN) * unit(heard * gain * (i % 3 === 0 ? 1 : 0.72) * texture * 1.35);
}

/** Only the taller ticks take the speaker's colour (`GlassPillWaveformModel.tint`). */
function tickTint(length: number): number {
  const reach = (length - TICK_MIN) / (TICK_MAX - TICK_MIN);
  const x = unit((reach - 0.55) / 0.45);
  return 0.75 * x * x * (3 - 2 * x);
}

const tickRect = (length: number) => ({ y: (-TRACK - length / 2).toFixed(3), height: length.toFixed(3) });

function updateTickRing(ring: SVGGElement, ticks: Element[][], lengths: number[], t: number, dt: number, gain: number) {
  // Quick to rise, slower to fall, as in the app.
  const attack = 1 - Math.pow(0.5, dt * 60);
  const release = 1 - Math.pow(0.84, dt * 60);
  ticks.forEach((parts, i) => {
    const target = tickLength(i, t, gain);
    lengths[i] += (target - lengths[i]) * (target > lengths[i] ? attack : release);
    const { y, height } = tickRect(lengths[i]);
    for (const part of parts) {
      part.setAttribute("y", y);
      part.setAttribute("height", height);
    }
    const tip = parts.at(1);
    if (tip) tip.setAttribute("fill-opacity", tickTint(lengths[i]).toFixed(3));
  });
  // A call takes turns: you, then them.
  ring.style.setProperty("--gc-tip", Math.sin(t * 1.3 - Math.PI / 2) * Math.sin(t * 0.65) > 0 ? THEM : YOU);
}

export function GlassCirclePreview({ state, clear }: { state: CircleState; clear: boolean }) {
  const theme = useResolvedTheme();
  const reduce = useReducedMotion();
  const surfaceVisible = useSurfaceVisible();
  const ring = useRef<SVGGElement>(null);
  const gradient = useId();
  const speaking = state !== "working";
  // Loud enough in a call for both speakers' colours to show at the tips.
  const gain = state === "meeting" ? 1.6 : 1.15;
  const alt = GLASS_CIRCLE_STATES.find((c) => c.id === state)?.alt;

  useEffect(() => {
    const ringEl = ring.current;
    if (!speaking || reduce || !surfaceVisible || !ringEl) return;
    const ticks = [...ringEl.querySelectorAll("g")].map((g) => [...g.children]);
    const lengths = TICKS.map((i) => tickLength(i, STILL_AT, gain));
    let last = performance.now();
    const start = last - STILL_AT * 1000;
    let frame = requestAnimationFrame(function draw(now) {
      const dt = Math.min(0.05, Math.max(0, (now - last) / 1000));
      last = now;
      updateTickRing(ringEl, ticks, lengths, (now - start) / 1000, dt, gain);
      frame = requestAnimationFrame(draw);
    });
    return () => cancelAnimationFrame(frame);
  }, [speaking, reduce, gain, surfaceVisible]);

  return (
    <svg
      className="gc"
      viewBox="-18 -18 36 36"
      role="img"
      aria-label={alt}
      data-state={state}
      data-glass={clear ? `clear-${theme}` : "dark"}
    >
      <defs>
        <linearGradient id={`${gradient}rim`} x1="0" y1="0" x2="1" y2="1">
          <stop offset="0" className="gc-rim-a" />
          <stop offset=".28" className="gc-rim-b" />
          <stop offset=".56" className="gc-rim-c" />
          <stop offset="1" className="gc-rim-d" />
        </linearGradient>
        <linearGradient id={`${gradient}sheen`} x1="0" y1="0" x2="0" y2="1">
          <stop offset="0" className="gc-sheen" />
          <stop offset=".5" stopColor="#fff" stopOpacity="0" />
        </linearGradient>
        <linearGradient id={`${gradient}lip`} x1="0" y1="0" x2="0" y2="1">
          <stop offset="0" className="gc-lip-top" />
          <stop offset=".16" className="gc-lip-top" stopOpacity="0" />
        </linearGradient>
        <linearGradient id={`${gradient}well`} x1="0" y1="0" x2="0" y2="1">
          <stop offset=".5" stopColor="#fff" stopOpacity="0" />
          <stop offset="1" className="gc-well-rim" />
        </linearGradient>
      </defs>

      <circle className="gc-glass" r="17" />
      <circle r="17" fill={`url(#${gradient}sheen)`} />
      <circle className="gc-edge" r="17" />
      <circle r="16.625" fill="none" stroke={`url(#${gradient}rim)`} strokeWidth=".75" />

      <circle className="gc-well" r="10.5" />
      <circle r="10.5" fill={`url(#${gradient}lip)`} />
      <circle r="10.25" fill="none" stroke={`url(#${gradient}well)`} strokeWidth=".5" />

      <circle className="gc-latch" r={TRACK} pathLength="1" transform="rotate(-90)" />
      <g className="gc-ring" ref={ring}>
        {TICKS.map((i) => {
          const length = tickLength(i, STILL_AT, gain);
          const rect = { x: -1, width: 2, rx: 1, ...tickRect(length) };
          return (
            <g key={i} transform={`rotate(${i * 20})`}>
              <rect className="gc-tick" {...rect} />
              <rect className="gc-tip" {...rect} fill={`url(#${gradient}tip)`} fillOpacity={tickTint(length).toFixed(3)} />
            </g>
          );
        })}
        <linearGradient id={`${gradient}tip`} x1="0" y1="0" x2="0" y2="1">
          <stop offset=".1" className="gc-tip-stop" />
          <stop offset=".6" className="gc-tip-stop" stopOpacity="0" />
        </linearGradient>
      </g>

      <g className="gc-mark">
        {MARKS.map((k) => {
          const a = (k / 6) * 2 * Math.PI - Math.PI / 2;
          return (
            <circle
              key={k}
              className="gc-dot"
              cx={(5.02 * Math.cos(a)).toFixed(3)}
              cy={(5.02 * Math.sin(a)).toFixed(3)}
              r="1.48"
            />
          );
        })}
      </g>
      <circle className="gc-core" r="4" />
    </svg>
  );
}
