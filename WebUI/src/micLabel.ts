// Compact microphone labels for meeting indicators. Mirrors
// `MeetingIndicatorLabel` in Sources/Resonant/Shared/MeetingIndicatorStyle.swift;
// keep the two in step.

/** Default length for a microphone label on a meeting indicator, ellipsis included. */
export const MIC_LABEL_LENGTH = 14;

/** Words that carry no identity on their own; mirrors `MicLabelFormatter.genericLeftovers`. */
const GENERIC_LEFTOVERS = new Set([
  "external", "built-in", "builtin", "internal", "usb", "default", "system", "headset",
]);

const GENERIC_SUFFIXES = [" microphone array", " microphone", " mic"] as const;

/** `text` cut to at most `maxLength` characters with a trailing "…", at a word break in the second half when there is one. */
export function truncateLabel(text: string, maxLength: number): string {
  const limit = Math.max(2, maxLength);
  const chars = [...text];
  if (chars.length <= limit) return text;
  const head = chars.slice(0, limit - 1).join("");
  let cut = head;
  if (!/\s/.test(chars[limit - 1])) {
    const space = head.lastIndexOf(" ");
    if (space >= Math.floor(limit / 2)) cut = head.slice(0, space);
  }
  const trimmed = cut.replace(/^[\s\p{P}]+|[\s\p{P}]+$/gu, "");
  return (trimmed || head) + "…";
}

/**
 * A short microphone name: "MacBook Pro Microphone" → "MacBook Pro",
 * "Tobias’s AirPods Pro" → "AirPods Pro", then cut to `maxLength`.
 * Null for a missing or blank name.
 */
export function shortMicName(name: string | null | undefined, maxLength = MIC_LABEL_LENGTH): string | null {
  const trimmed = name?.trim();
  if (!trimmed) return null;
  let label = trimmed.split(/\s+/).join(" ");

  // "(Built-in)", "(2)", "(USB Audio)": detail for the full menu, not the indicator.
  if (label.endsWith(")")) {
    const open = label.lastIndexOf("(");
    if (open >= 0) {
      const rest = label.slice(0, open).trim();
      if (rest) label = rest;
    }
  }

  // An owner's name on the first word: "Tobias’s AirPods Pro".
  for (const marker of ["’s ", "'s "]) {
    const at = label.indexOf(marker);
    if (at >= 0 && !label.slice(0, at).includes(" ")) {
      const rest = label.slice(at + marker.length).trim();
      if (rest) label = rest;
      break;
    }
  }

  // "Microphone" / "Microphone Array" says nothing next to a mic glyph,
  // except when stripping leaves only a generic modifier like "Built-in".
  const lowered = label.toLowerCase();
  for (const suffix of GENERIC_SUFFIXES) {
    if (lowered.endsWith(suffix)) {
      const rest = label.slice(0, label.length - suffix.length).trim();
      if (rest) {
        label = GENERIC_LEFTOVERS.has(rest.toLowerCase()) ? `${rest} Mic` : rest;
      }
      break;
    }
  }

  return truncateLabel(label, maxLength);
}

/** What a screen reader hears for the meeting's input: "AirPods Pro and system audio". */
export function micDescription(name: string | null | undefined, systemAudio: boolean | null | undefined): string | null {
  const mic = name?.trim();
  if (mic) return systemAudio ? `${mic} and system audio` : systemAudio === false ? `${mic} only` : mic;
  return systemAudio ? "System audio" : null;
}
