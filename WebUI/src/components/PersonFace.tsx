import { useEffect, useState } from "react";
import { call } from "../bridge";

// A person's face when there's no photo: their company's website icon, from
// the email domain (Swift fetches it from the company's own site and caches
// it). Personal mail (Gmail, Outlook, Proton…) and misses show initials.

const PERSONAL = new Set([
  "gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com", "msn.com", "icloud.com", "me.com", "mac.com",
  "yahoo.com", "ymail.com", "proton.me", "protonmail.com", "pm.me", "aol.com", "gmx.com", "gmx.de", "gmx.net", "web.de",
  "hey.com", "fastmail.com", "zoho.com", "yandex.com", "mail.com", "tutanota.com", "tuta.io", "qq.com", "duck.com",
]);

export function emailDomain(email: string | null | undefined): string | null {
  const at = email?.lastIndexOf("@") ?? -1;
  if (!email || at < 0) return null;
  const d = email.slice(at + 1).trim().toLowerCase();
  if (!d.includes(".") || PERSONAL.has(d) || d.endsWith("calendar.google.com") || /^(yahoo|hotmail|outlook)\./.test(d)) return null;
  return d;
}

const icons = new Map<string, string | null>();
const waiting = new Map<string, Set<() => void>>();
let queued = new Set<string>();
let scheduled = false;

function request(domain: string, notify: () => void) {
  if (icons.has(domain)) return;
  if (!waiting.has(domain)) { waiting.set(domain, new Set()); queued.add(domain); }
  waiting.get(domain)!.add(notify);
  if (scheduled) return;
  scheduled = true;
  // One batch per frame: a list of 40 rows asks Swift once.
  requestAnimationFrame(async () => {
    const domains = [...queued];
    queued = new Set();
    scheduled = false;
    const result = await call("icons.domains", { domains }).catch(() => ({} as Record<string, string>));
    for (const d of domains) {
      icons.set(d, result[d] ?? null);
      waiting.get(d)?.forEach((fn) => fn());
      waiting.delete(d);
    }
  });
}

export function useDomainIcon(email: string | null | undefined): string | null {
  const domain = emailDomain(email);
  const [icon, setIcon] = useState<string | null>(() => (domain ? icons.get(domain) ?? null : null));
  useEffect(() => {
    if (!domain) { setIcon(null); return; }
    setIcon(icons.get(domain) ?? null);
    let live = true;
    request(domain, () => { if (live) setIcon(icons.get(domain) ?? null); });
    return () => { live = false; };
  }, [domain]);
  return icon;
}

// How a square site icon sits in a round face. Icons that are already round or
// have clear corners (Speedinvest's dot) fill the circle; full-bleed squares and
// wide marks would lose their corners, so they sit inset on white.
const fits = new Map<string, boolean>();
function measureFit(src: string): Promise<boolean> {
  return new Promise((resolve) => {
    const img = new Image();
    img.onload = () => {
      try {
        const n = 32, c = document.createElement("canvas");
        c.width = c.height = n;
        const ctx = c.getContext("2d", { willReadFrequently: true })!;
        ctx.drawImage(img, 0, 0, n, n);
        const d = ctx.getImageData(0, 0, n, n).data;
        const px = (x: number, y: number) => d.slice((y * n + x) * 4, (y * n + x) * 4 + 4);
        const isInk = (p: Uint8ClampedArray) => p[3]! > 200 && !(p[0]! > 235 && p[1]! > 235 && p[2]! > 235);
        // A solid tile (coloured square, ink in all four corners) reads as a round badge when cropped.
        const corners = [px(4, 4), px(n - 5, 4), px(4, n - 5), px(n - 5, n - 5)]; // inset, so rounded tiles count
        if (corners.every(isInk)) { resolve(true); return; }
        let clipped = 0;
        for (let y = 0; y < n; y++) for (let x = 0; x < n; x++) {
          const dx = x + .5 - n / 2, dy = y + .5 - n / 2;
          if (dx * dx + dy * dy <= (n / 2 - .5) ** 2) continue; // inside the circle
          const i = (y * n + x) * 4;
          const ink = d[i + 3]! > 40 && !(d[i]! > 235 && d[i + 1]! > 235 && d[i + 2]! > 235);
          if (ink) clipped++;
        }
        resolve(clipped < 6);
      } catch { resolve(false); }
    };
    img.onerror = () => resolve(false);
    img.src = src;
  });
}
function useFit(src: string | null): boolean | null {
  const [fit, setFit] = useState<boolean | null>(() => (src ? fits.get(src) ?? null : null));
  useEffect(() => {
    if (!src) return;
    if (fits.has(src)) { setFit(fits.get(src)!); return; }
    let live = true;
    measureFit(src).then((v) => { fits.set(src, v); if (live) setFit(v); });
    return () => { live = false; };
  }, [src]);
  return fit;
}

const initialsOf = (s: string) => s.split(/[\s@.]+/).filter(Boolean).slice(0, 2).map((w) => w[0]!.toUpperCase()).join("");

/** A round face: company icon when there is one, else initials. */
export function PersonFace({ name, email, letters = 1, className = "face" }: {
  name: string | null; email: string | null; letters?: 1 | 2; className?: string;
}) {
  const icon = useDomainIcon(email);
  const fit = useFit(icon);
  const label = name ?? email ?? "?";
  if (icon && fit !== null) {
    return (
      <span className={className + " face-img" + (fit ? " fill" : "")} title={label}>
        <img src={icon} alt="" draggable={false} />
      </span>
    );
  }
  return <span className={className} title={label}>{initialsOf(label).slice(0, letters)}</span>;
}
