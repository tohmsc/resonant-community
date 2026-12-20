import { readdirSync, readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it, vi } from "vitest";
import { Icons } from "../components/Icons";
import { installTips } from "../tips";

const __dirname = dirname(fileURLToPath(import.meta.url));
const webUISrc = resolve(__dirname, "..");
const bundlePath = resolve(webUISrc, "../../Sources/Resonant/WebUIBundle/index.html");

function walkSourceFiles(dir: string, exts: string[]): string[] {
  const out: string[] = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    if (entry.name === "__tests__" || entry.name === "node_modules") continue;
    const full = join(dir, entry.name);
    if (entry.isDirectory()) out.push(...walkSourceFiles(full, exts));
    else if (exts.some((ext) => entry.name.endsWith(ext))) out.push(full);
  }
  return out;
}

describe("WebUI design & tooltip invariants", () => {
  it("never exposes or uses sparkle/star icons or glyphs anywhere in WebUI source or bundle", () => {
    for (const key of Object.keys(Icons)) {
      expect(key).not.toMatch(/^(sparkle|star)/i);
    }

    const bannedGlyphs = /[✨★✦⭐🌟✩✪✫✬✭✮✯✰✴✵✶✷✸✹✧]/u;
    for (const file of walkSourceFiles(webUISrc, [".ts", ".tsx", ".css"])) {
      const src = readFileSync(file, "utf8");
      expect(src, `${file} contains a banned sparkle/star glyph`).not.toMatch(bannedGlyphs);
      if (file.endsWith(".ts") || file.endsWith(".tsx")) {
        expect(src, `${file} references Icons.sparkle/star`).not.toMatch(/\bIcons\.(?:sparkle|star)\w*\b/);
      }
    }

    const bundle = readFileSync(bundlePath, "utf8");
    expect(bundle).not.toMatch(bannedGlyphs);
  });

  it("sets delay={0} on every Base UI Tooltip.Trigger and avoids delays in tips.ts", () => {
    for (const file of walkSourceFiles(webUISrc, [".ts", ".tsx"])) {
      const src = readFileSync(file, "utf8");
      const matches = src.matchAll(/<Tooltip\.Trigger\b([^>]*)>/g);
      for (const m of matches) {
        expect(m[1], `${file}: <Tooltip.Trigger> must include delay={0}`).toMatch(/\bdelay\s*=\s*\{\s*0\s*\}/);
      }
    }
    const tipsSrc = readFileSync(join(webUISrc, "tips.ts"), "utf8");
    expect(tipsSrc).not.toMatch(/\bset(?:Timeout|Interval)\s*\(/);
  });

  it("shows shared tips.ts tooltips synchronously at 0 ms on hover and keyboard focus", () => {
    vi.useFakeTimers();
    const btn = document.createElement("button");
    btn.type = "button";
    btn.setAttribute("data-tip", "Instant tip");
    const origMatches = btn.matches.bind(btn);
    btn.matches = ((sel: string) => (sel === ":focus-visible" ? true : origMatches(sel))) as typeof btn.matches;
    try {
      installTips();
      document.body.appendChild(btn);

      // Hover path: 0 ms synchronous display and pointerout dismissal.
      btn.dispatchEvent(new Event("pointerover", { bubbles: true }));
      const tip = document.querySelector<HTMLElement>(".tip-float");
      expect(tip).not.toBeNull();
      expect(tip?.hidden).toBe(false);
      expect(tip?.textContent).toBe("Instant tip");

      btn.dispatchEvent(new Event("pointerout", { bubbles: true }));
      expect(tip?.hidden).toBe(true);

      // Keyboard focus-visible path: 0 ms display, Escape dismissal, and focusout dismissal.
      btn.dispatchEvent(new Event("focusin", { bubbles: true }));
      expect(tip?.hidden).toBe(false);
      expect(tip?.textContent).toBe("Instant tip");

      document.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
      expect(tip?.hidden).toBe(true);

      btn.dispatchEvent(new Event("focusout", { bubbles: true }));
      btn.dispatchEvent(new Event("focusin", { bubbles: true }));
      expect(tip?.hidden).toBe(false);
      btn.dispatchEvent(new Event("focusout", { bubbles: true }));
      expect(tip?.hidden).toBe(true);
    } finally {
      btn.remove();
      vi.useRealTimers();
    }
  });
});
