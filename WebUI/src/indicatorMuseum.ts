import type { DictationIndicatorStyle, MeetingIndicatorStyle } from "./bridge";
import { isWindowsPlatform } from "./platform";

// Settings › Indicators: every way Resonant shows it's listening, as a museum
// you step through one exhibit at a time. Two wings (Dictation, Meetings), each
// with its own exhibit in use. This file is the pure model: exhibit order,
// placards, navigation and deep links. The screen is screens/IndicatorMuseum.tsx.

export type Wing = "dictation" | "meetings";
export const WINGS: readonly Wing[] = ["dictation", "meetings"];

export const DICTATION_EXHIBITS: readonly DictationIndicatorStyle[] = [
  "notch",
  "bottomPill",
  "glassOrb",
  "caretDot",
  "bezelSlit",
  "menuBarGlyph",
  "leftMarginSliver",
  "cornerChamfer",
  "windowCornerPip",
];
export const MEETING_EXHIBITS: readonly MeetingIndicatorStyle[] = ["screenEdge", "notch"];


export function exhibitsIn(wing: Wing): readonly string[] {
  return wing === "dictation" ? DICTATION_EXHIBITS : MEETING_EXHIBITS;
}

/* ── navigation ─────────────────────────────────────────────────────────── */

/** Where you stand in the museum: the wing, and the exhibit you last looked at in each. */
export interface MuseumState {
  wing: Wing;
  index: Record<Wing, number>;
}

/** `i` folded into 0…count-1, so stepping past either end comes round to the other. */
export function wrapIndex(i: number, count: number): number {
  if (count <= 0 || !Number.isFinite(i)) return 0;
  return ((Math.trunc(i) % count) + count) % count;
}

/** One step through the current wing: -1 back, +1 on, wrapping at the ends. */
export function stepExhibit(state: MuseumState, delta: number): MuseumState {
  const count = exhibitsIn(state.wing).length;
  return { ...state, index: { ...state.index, [state.wing]: wrapIndex(state.index[state.wing] + delta, count) } };
}

/** Jump to an exhibit of the current wing (thumbnail rail, Home/End). */
export function goToExhibit(state: MuseumState, index: number): MuseumState {
  const count = exhibitsIn(state.wing).length;
  return { ...state, index: { ...state.index, [state.wing]: wrapIndex(index, count) } };
}

/** Into the other wing; each wing remembers the exhibit you left it on. */
export function switchWing(state: MuseumState, wing: Wing): MuseumState {
  return state.wing === wing ? state : { ...state, wing };
}

/** The exhibit you're standing at. */
export function currentExhibit(state: MuseumState): string {
  const list = exhibitsIn(state.wing);
  return list[wrapIndex(state.index[state.wing], list.length)];
}

/** Whether an exhibit is the one in use in its wing. */
export function isInUse(state: MuseumState, inUse: Record<Wing, string>): boolean {
  return currentExhibit(state) === inUse[state.wing];
}

export type MuseumKeyAction = { type: "step"; delta: -1 | 1 } | { type: "goto"; index: "first" | "last" };

/** Keys that walk the museum. Arrow keys inside a control that uses them
 *  itself (a slider, a radio group, a text field) are left to that control. */
export function museumKeyAction(
  key: string,
  target?: { tagName?: string; role?: string | null; type?: string | null; isContentEditable?: boolean } | null,
): MuseumKeyAction | null {
  if (target) {
    const tag = target.tagName?.toUpperCase();
    if (tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" || target.isContentEditable) return null;
    if (target.role === "radio" || target.role === "slider" || target.role === "tab" || target.role === "option") return null;
  }
  switch (key) {
    case "ArrowLeft":
      return { type: "step", delta: -1 };
    case "ArrowRight":
      return { type: "step", delta: 1 };
    case "Home":
      return { type: "goto", index: "first" };
    case "End":
      return { type: "goto", index: "last" };
    default:
      return null;
  }
}

export function applyKeyAction(state: MuseumState, action: MuseumKeyAction): MuseumState {
  if (action.type === "step") return stepExhibit(state, action.delta);
  return goToExhibit(state, action.index === "first" ? 0 : exhibitsIn(state.wing).length - 1);
}

/* ── deep links ─────────────────────────────────────────────────────────── */

/** Anchors that land in a wing: the wing itself, the old picker names, or an exhibit. */
const WING_ANCHORS: Record<string, Wing> = {
  dictation: "dictation",
  "dictation-indicator": "dictation",
  "microphone-indicator": "dictation",
  "mic-indicator": "dictation",
  meetings: "meetings",
  meeting: "meetings",
  "meeting-indicator": "meetings",
  "recording-indicator": "meetings",
};

/** The Glass Circle is a shape of the Bottom Pill, not an exhibit of its own. */
const GLASS_CIRCLE_ANCHORS = new Set(["glassCircle", "glass-circle", "dictation-glassCircle"]);

/** `#glassOrb`, `#meeting-notch`, `#dictation-notch`, `#screenEdge`… → the exhibit. */
export function resolveMuseumAnchor(anchor: string | null | undefined): { wing: Wing; exhibit: string | null } | null {
  const a = anchor?.trim();
  if (!a) return null;
  if (WING_ANCHORS[a]) return { wing: WING_ANCHORS[a], exhibit: null };
  if (GLASS_CIRCLE_ANCHORS.has(a)) return { wing: "dictation", exhibit: "bottomPill" };
  const prefixed = /^(dictation|meeting|meetings)-(.+)$/.exec(a);
  if (prefixed) {
    const wing: Wing = prefixed[1] === "dictation" ? "dictation" : "meetings";
    return exhibitsIn(wing).includes(prefixed[2]) ? { wing, exhibit: prefixed[2] } : null;
  }
  // A bare id: "notch" is in both wings and means dictation, the larger one.
  if ((DICTATION_EXHIBITS as readonly string[]).includes(a)) return { wing: "dictation", exhibit: a };
  if ((MEETING_EXHIBITS as readonly string[]).includes(a)) return { wing: "meetings", exhibit: a };
  return null;
}

/** Where you start: each wing on the exhibit in use, and the wing (and exhibit) a deep link names. */
export function initialMuseumState(inUse: Partial<Record<Wing, string>>, anchor?: string | null): MuseumState {
  const indexOf = (wing: Wing, id: string | null | undefined) => {
    const i = id ? exhibitsIn(wing).indexOf(id) : -1;
    return i >= 0 ? i : 0;
  };
  const state: MuseumState = {
    wing: "dictation",
    index: { dictation: indexOf("dictation", inUse.dictation), meetings: indexOf("meetings", inUse.meetings) },
  };
  const target = resolveMuseumAnchor(anchor);
  if (!target) return state;
  return {
    wing: target.wing,
    index: target.exhibit ? { ...state.index, [target.wing]: indexOf(target.wing, target.exhibit) } : state.index,
  };
}

/** The indicator pickers used to live in Dictation and Meetings. A link to one
 *  of them (or to an indicator anchor on any page) now opens the museum. */
export function indicatorsRedirect(page: string, anchor: string | null | undefined): { page: "indicators"; anchor: string } | null {
  const target = resolveMuseumAnchor(anchor);
  if (!target) return null;
  // Only anchors that name an indicator move; "#dictation" on its own page stays put.
  const named = anchor!.trim();
  if (page === "dictation" && named === "dictation") return null;
  if (page === "meetings" && (named === "meetings" || named === "meeting")) return null;
  if (page === "indicators") return null;
  return { page: "indicators", anchor: named };
}

/* ── placards ───────────────────────────────────────────────────────────── */

export interface Placard {
  name: string;
  /** One line: what it is and what it does. */
  line: string;
  size: string;
  where: string;
  bestFor: string;
  /** How it says which microphone is listening. */
  mic: string;
  /** Anything else worth knowing, shown small under the placard. */
  note?: string;
}

const MIC_ON_HOVER = "Hover it to see the mic. It shows inside only if there’s a problem.";

export function dictationPlacard(id: DictationIndicatorStyle, hasNotch: boolean): Placard {
  switch (id) {
    case "notch":
      return hasNotch
        ? {
            name: "Top Notch",
            line: "Grows out of the camera notch while you talk, with your words underneath.",
            size: "Notch width",
            where: "Top center, around the notch",
            bestFor: "Reading your words as you speak",
            mic: MIC_ON_HOVER,
          }
        : {
            name: "Top Bar",
            line: "Drops down from the menu bar while you talk, with your words underneath.",
            size: "Menu bar height",
            where: "Top center, below the menu bar",
            bestFor: "Reading your words as you speak",
            mic: MIC_ON_HOVER,
          };
    case "bottomPill":
      return {
        name: "Bottom Pill",
        line: "A dark pill above the Dock with your words, how to stop, and the mic you’re using.",
        size: "300 pt wide (Classic)",
        where: "Bottom center, above the Dock",
        bestFor: "Long dictations you want to read back",
        mic: "Named in the pill, always.",
      };
    case "glassOrb":
      return {
        name: "Glass Orb",
        line: "A small glass orb that breathes with your voice. Drag it anywhere; click it to go hands-free or stop.",
        size: "24–44 pt",
        where: "Floating, wherever you leave it",
        bestFor: "A calm presence you can move",
        mic: MIC_ON_HOVER,
      };
    case "caretDot":
      return {
        name: "Caret Dot",
        line: "A tiny dot that rides next to your text cursor.",
        size: "16×16 pt",
        where: "Beside the text cursor",
        bestFor: "Keeping your eyes on the words",
        mic: MIC_ON_HOVER,
        note: "In apps that don’t share where the cursor is, it sits at the focused field’s corner, then by the pointer.",
      };
    case "bezelSlit":
      return {
        name: "Bezel Slit",
        line: "A hairline of light along the bottom edge of the screen.",
        size: "68×2.5 pt",
        where: "Bottom edge, center",
        bestFor: "The least distraction possible",
        mic: MIC_ON_HOVER,
      };
    case "menuBarGlyph":
      return {
        name: "Menu Bar Glyph",
        line: "Resonant’s menu bar icon comes alive while you talk.",
        size: "38×22 pt",
        where: "Menu bar, right side",
        bestFor: "Full-screen apps and a clear desktop",
        mic: MIC_ON_HOVER,
      };
    case "leftMarginSliver":
      return {
        name: "Left Margin Sliver",
        line: "A slim sliver on the left edge. Point at it to widen it and stop.",
        size: "4→22×36 pt",
        where: "Left edge, halfway down",
        bestFor: "Wide screens, and stopping with the mouse",
        mic: MIC_ON_HOVER,
      };
    case "cornerChamfer":
      return {
        name: "Corner Chamfer",
        line: "A quarter circle that glows in the bottom-left corner.",
        size: "22×22 pt",
        where: "Bottom-left corner",
        bestFor: "Catching it from the corner of your eye",
        mic: MIC_ON_HOVER,
      };
    case "windowCornerPip":
      return {
        name: "Window Corner Pip",
        line: "A dot on the corner of the window you’re dictating into.",
        size: "16×16 pt",
        where: "Top-right corner of the active window",
        bestFor: "Several windows side by side",
        mic: MIC_ON_HOVER,
      };
  }
}

export function meetingPlacard(id: MeetingIndicatorStyle, hasNotch: boolean): Placard {
  switch (id) {
    case "screenEdge":
      return {
        name: "Screen Edge",
        line: "A small tab on the right edge. Point at it for the time, the mic and Stop.",
        size: "Edge tab",
        where: "Right edge of the screen",
        bestFor: "Staying out of the way during calls",
        mic: "In the card that opens when you point at the tab.",
        note: "Hidden from screen sharing.",
      };
    case "notch":
      return {
        name: hasNotch ? "Top Notch" : "Top Bar",
        line: hasNotch ? "The time on one side of the notch, the mic on the other." : "The time and the mic in the menu bar.",
        size: "Menu bar height",
        where: hasNotch ? "Either side of the notch" : "Top center of the menu bar",
        bestFor: "Glancing at how long you’ve been recording",
        mic: "Named beside the notch, cut short so it never runs long.",
        note: "Hidden from screen sharing.",
      };
  }
}

/** While only the Glass pill is offered, each wing has one exhibit and these describe it,
 *  in the shape it's in: the pill, or the floating Glass Circle. */
export function glassOnlyPlacard(wing: Wing, opts?: { glassCircle?: boolean }): Placard {
  // On Windows a call has its own tab at the side; the pill is for dictation only.
  if (wing === "meetings" && isWindowsPlatform()) {
    return {
      name: "Glass Tab",
      line: "A small glass tab for a call: both voices, elapsed time and Stop. Point at it for Pause and the rest of the controls.",
      size: "Edge tab",
      where: "Side of the screen; drag to move it",
      bestFor: "Staying out of the way during calls",
      mic: "Pick another in the meeting controls.",
      note: "Hidden from screen sharing.",
    };
  }
  if (opts?.glassCircle) {
    return wing === "dictation"
      ? {
          name: "Glass Circle",
          line: `The Glass Pill, shrunk to a floating ${isWindowsPlatform() ? "60 px" : "34 pt"} circle you can drag anywhere on screen. Live words, models, and mics expand out of it.`,
          size: isWindowsPlatform() ? "60×60 px, 66×66 px while recording" : "34×34 pt",
          where: "Floating, wherever you leave it",
          bestFor: "Minimal footprint without losing hover controls",
          mic: "Point at the circle for the mic or model, or click to go hands-free.",
        }
      : {
          name: "Glass Circle",
          line: "The same floating circle for a call: a recording dot, a pulse for both voices, and Pause, Notes, and Stop when you point at it.",
          size: "34×34 pt",
          where: "Floating, wherever you leave it",
          bestFor: "One minimal circle for both calls and dictation",
          mic: "Point at the circle to switch mics, or pause and open notes.",
          note: "Hidden from screen sharing.",
        };
  }
  return wing === "dictation"
    ? {
        name: "Glass Pill",
        line: "A small glass pill above the Dock: who made the model, your voice, and the mic. Point at a part to change it.",
        size: "144×34 pt",
        where: "Bottom center, above the Dock",
        bestFor: "Seeing that it hears you, without reading anything",
        mic: "Point at the mic to see it or pick another.",
      }
    : {
        name: "Glass Pill",
        line: "The dictation pill morphs for a call: both voices, elapsed time, mic, and Stop above the Dock.",
        size: "34 pt tall",
        where: "Bottom center, above the Dock",
        bestFor: "One cohesive indicator for calls and dictation",
        mic: "Point at the mic to switch, or at the red dot for Pause, Bookmark, and Notes.",
        note: "Hidden from screen sharing.",
      };
}

export function placardFor(wing: Wing, id: string, hasNotch: boolean): Placard {
  return wing === "dictation"
    ? dictationPlacard(id as DictationIndicatorStyle, hasNotch)
    : meetingPlacard(id as MeetingIndicatorStyle, hasNotch);
}

export const WING_LABEL: Record<Wing, string> = { dictation: "Dictation", meetings: "Meetings" };

/** What a screen reader hears when you arrive at an exhibit. */
export function exhibitAnnouncement(state: MuseumState, inUse: Record<Wing, string>, hasNotch: boolean): string {
  const list = exhibitsIn(state.wing);
  const i = wrapIndex(state.index[state.wing], list.length);
  const name = placardFor(state.wing, list[i], hasNotch).name;
  const status = list[i] === inUse[state.wing] ? "In use." : "Not in use.";
  return `${name}, ${i + 1} of ${list.length}, ${WING_LABEL[state.wing]} wing. ${status}`;
}

/* ── where the mic tooltip goes (mirrors MicroMicDisplayPolicy in Swift) ── */

export type TipEdge = "above" | "below" | "left" | "right";

/** The side of a dictation indicator its mic tooltip sits on: away from the
 *  edge it hugs. The orb follows its resting spot (x, y run 0–1 from the
 *  bottom-left, like `glassOrbPositionX/Y`). */
export function micTipEdge(id: DictationIndicatorStyle, orb?: { x: number; y: number }): TipEdge {
  switch (id) {
    case "leftMarginSliver":
      return "right";
    case "windowCornerPip":
    case "menuBarGlyph":
    case "notch":
      return "below";
    case "caretDot":
    case "bezelSlit":
    case "cornerChamfer":
    case "bottomPill":
      return "above";
    case "glassOrb": {
      const x = orb?.x ?? 0.5;
      const y = orb?.y ?? 0;
      if (Math.abs(y - 0.5) <= 0.25) {
        if (x <= 0.15) return "right";
        if (x >= 0.85) return "left";
      }
      return y > 0.5 ? "below" : "above";
    }
  }
}
