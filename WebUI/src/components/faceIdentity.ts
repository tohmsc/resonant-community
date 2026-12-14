import type { SimpleIcon } from "simple-icons";
import { resolveBrand, WORDMARK_BRAND_IDS, type BrandSource } from "../brands";
import { companyGlyph } from "../companies";

// Pure identity helpers behind <PersonFace>: which emails and work domains a
// person has, which company logo they map to, and the seeded default mark for
// everyone with neither a photo nor a logo.

const PERSONAL = new Set([
  "gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com", "msn.com", "icloud.com", "me.com", "mac.com",
  "yahoo.com", "ymail.com", "proton.me", "protonmail.com", "pm.me", "aol.com", "gmx.com", "gmx.de", "gmx.net", "web.de",
  "hey.com", "fastmail.com", "zoho.com", "yandex.com", "mail.com", "tutanota.com", "tuta.io", "qq.com", "duck.com",
]);

function isWorkDomain(d: string): boolean {
  return d.includes(".") && !PERSONAL.has(d) && !d.endsWith("calendar.google.com") && !/^(yahoo|hotmail|outlook)\./.test(d);
}

/** The company domain of a work email; null for personal mail (Gmail, Outlook, Proton…) and calendar ids. */
export function emailDomain(email: string | null | undefined): string | null {
  const at = email ? email.lastIndexOf("@") : -1;
  if (!email || at < 0) return null;
  const d = email.slice(at + 1).trim().toLowerCase();
  return isWorkDomain(d) ? d : null;
}

const clean = (s: string) => s.trim().toLowerCase();
const unique = (list: string[]) => [...new Set(list.filter(Boolean))];

/** The person's primary email first, then merged aliases, normalised and deduped. */
export function faceEmails(email: string | null | undefined, aliases: readonly string[] | undefined): string[] {
  const rest = aliases ?? [];
  const all = email ? [email, ...rest] : [...rest];
  return unique(all.map(clean).filter((e) => e.includes("@")));
}

/** Work domains from the emails, then the company the person is filed under. */
export function faceDomains(emails: readonly string[], companyDomain: string | null | undefined): string[] {
  const company = companyDomain ? clean(companyDomain).replace(/^www\./, "") : "";
  const fromEmails = emails.map(emailDomain).filter((d): d is string => d !== null);
  return unique([...fromEmails, isWorkDomain(company) ? company : ""]);
}

export type FaceLogo =
  | { kind: "brand"; source: BrandSource; name: string }
  | { kind: "glyph"; glyph: SimpleIcon; name: string };

/** A bundled logo for the first domain that has one: a known brand, then a Simple Icons company glyph. */
export function pickLogo(domains: readonly string[]): FaceLogo | null {
  for (const d of domains) {
    const source = { url: `https://${d}` };
    const brand = resolveBrand(source);
    const hasUsableMark = Boolean(brand && (brand.image || (brand.icon && !WORDMARK_BRAND_IDS.has(brand.id))));
    if (brand && hasUsableMark) return { kind: "brand", source, name: brand.name };
  }
  for (const d of domains) {
    const glyph = companyGlyph(d);
    if (glyph) return { kind: "glyph", glyph, name: glyph.title };
  }
  return null;
}

/** First non-empty text, for labels and seeds without chaining `??`. */
export function firstText(...values: (string | null | undefined)[]): string {
  return values.find((v): v is string => typeof v === "string" && v.trim() !== "") ?? "";
}

export const initialsOf = (s: string) =>
  s.split(/[\s@.]+/).filter(Boolean).slice(0, 2).map((w) => w.slice(0, 1).toUpperCase()).join("");

// ---------------------------------------------------------------- default mark

/** Six quiet shapes; each reads as a distinct silhouette even at 20px. */
export const FACE_MOTIFS = ["orbit", "split", "corner", "pair", "band", "ring"] as const;
export type FaceMotif = (typeof FACE_MOTIFS)[number];
/** Near-neutral hues (cool slate → sage → sand → clay → mauve), each at oklch chroma ≤ .03. */
export const FACE_TONES = 6;
const TURNS = [0, 90, 180, 270] as const;

export interface FaceMarkSpec { tone: number; motif: FaceMotif; turn: (typeof TURNS)[number] }

/** FNV-1a: tiny, stable across runs and platforms, well spread for short ids. */
export function seedHash(seed: string): number {
  let h = 0x811c9dc5;
  for (let i = 0; i < seed.length; i++) {
    h ^= seed.charCodeAt(i);
    h = Math.imul(h, 0x01000193) >>> 0;
  }
  return h;
}

export function faceMark(seed: string): FaceMarkSpec {
  const h = seedHash(clean(seed) || "?");
  return {
    tone: h % FACE_TONES,
    motif: FACE_MOTIFS[(h >>> 4) % FACE_MOTIFS.length] ?? "orbit",
    turn: TURNS[(h >>> 9) % TURNS.length] ?? 0,
  };
}
