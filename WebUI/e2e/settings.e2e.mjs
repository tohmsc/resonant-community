// End-to-end checks for Settings, run in a real Chromium against the Vite dev
// server and its mock bridge (src/mockBridge.ts):
//
//   npm --prefix WebUI run test:e2e
//
// Playwright is not a WebUI dependency. The script loads it from
// PLAYWRIGHT_MODULE_PATH (a playwright or playwright-core package folder), then
// from the local tools install, then from a normal `playwright-core` /
// `playwright` import. CI installs it next to the job (see .github/workflows/ci.yml).
//
// Every request the UI sends is recorded in window.__resonantCallLog (bridge.ts,
// dev builds only), so control checks assert the exact `settings.update` patch.

import { createRequire } from "node:module";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, resolve } from "node:path";
import assert from "node:assert/strict";
import { createServer } from "vite";

const HERE = dirname(fileURLToPath(import.meta.url));
const WEBUI = resolve(HERE, "..");
const DEFAULT_PLAYWRIGHT = "/Users/example/.local/tools/node-v22.22.2-darwin-arm64/lib/node_modules/playwright/node_modules/playwright-core";

async function loadPlaywright() {
  const require = createRequire(import.meta.url);
  for (const path of [process.env.PLAYWRIGHT_MODULE_PATH, DEFAULT_PLAYWRIGHT]) {
    if (path && existsSync(path)) return require(path);
  }
  for (const name of ["playwright-core", "playwright"]) {
    try {
      return await import(name);
    } catch {
      // try the next one
    }
  }
  throw new Error("Playwright not found. Set PLAYWRIGHT_MODULE_PATH to a playwright or playwright-core folder.");
}

// ── harness ──────────────────────────────────────────────────────────────────

const results = [];

async function test(name, fn) {
  const started = Date.now();
  try {
    await fn();
    results.push({ name, ok: true });
    console.log(`  ✓ ${name} (${Date.now() - started} ms)`);
  } catch (err) {
    results.push({ name, ok: false, err });
    console.log(`  ✗ ${name}\n    ${String(err?.stack ?? err).split("\n").slice(0, 6).join("\n    ")}`);
  }
}

// The sidebar, in order: General · Dictation · Meetings · Indicator · AI · Privacy.
const PAGES = [
  { id: "general", heading: "General" },
  { id: "dictation", heading: "Dictation" },
  { id: "meetings", heading: "Meetings" },
  { id: "indicators", heading: "Indicator" },
  { id: "ai", heading: "AI" },
  { id: "privacy", heading: "Privacy" },
];
const SUBVIEWS = [
  { id: "speech-models", heading: "Speech Models", back: "Dictation" },
  { id: "vocabulary", heading: "Vocabulary", back: "Dictation" },
];

/** Opens a fresh page at `query`, collecting console errors and page errors. */
async function open(browser, query, { theme = "light", width = 1280, height = 900, reducedMotion = "no-preference" } = {}) {
  const context = await browser.newContext({ viewport: { width, height }, colorScheme: theme, reducedMotion });
  const page = await context.newPage();
  const errors = [];
  const requests = [];
  page.on("request", (r) => requests.push(r.url()));
  page.on("console", (m) => {
    if (m.type() === "error") errors.push(`console: ${m.text()}`);
  });
  page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
  await page.addInitScript(() => {
    window.__resonantCallLog = [];
  });
  const sep = query.includes("?") ? "&" : "?";
  await page.goto(`${baseURL}/${query}${sep}theme=${theme}`, { waitUntil: "load" });
  await page.locator(".scr-head h1").first().waitFor({ state: "visible", timeout: 15_000 });
  return {
    page,
    errors,
    requests,
    async close() {
      await context.close();
    },
  };
}

// The heading text, without a trailing count ("Vocabulary 3 words" → "Vocabulary").
const heading = (page) =>
  page.locator(".scr-head h1").first().evaluate((h) => (h.firstChild?.textContent ?? h.textContent ?? "").trim());

async function settle(page) {
  // Let mock bridge calls resolve and React commit.
  await page.waitForLoadState("networkidle").catch(() => {});
  await page.waitForTimeout(250);
}

function assertClean(errors, where) {
  assert.deepEqual(errors, [], `${where}: console or page errors`);
}

async function assertNoScreenErrors(page, where) {
  const shown = await page.locator(".scr-err").allInnerTexts();
  assert.deepEqual(shown, [], `${where}: .scr-err shown`);
}

/** The anchor exists, is visible, and every <details> around it is open. */
async function assertRevealed(page, anchor) {
  const el = page.locator(`#${anchor}`);
  await el.waitFor({ state: "attached", timeout: 10_000 });
  await page.waitForFunction(
    (id) => {
      const node = document.getElementById(id);
      if (!node) return false;
      for (let d = node.parentElement?.closest("details"); d; d = d.parentElement?.closest("details")) if (!d.open) return false;
      return true;
    },
    anchor,
    { timeout: 10_000 },
  );
  assert.ok(await el.isVisible(), `#${anchor} should be visible`);
}

async function patches(page) {
  return page.evaluate(() => (window.__resonantCallLog ?? []).filter((c) => c.method === "settings.update").map((c) => c.params?.patch ?? c.params));
}

async function clearLog(page) {
  await page.evaluate(() => {
    window.__resonantCallLog.length = 0;
  });
}

async function expectPatch(page, want) {
  await page.waitForFunction(() => (window.__resonantCallLog ?? []).some((c) => c.method === "settings.update"), null, { timeout: 5_000 });
  const got = await patches(page);
  assert.deepEqual(got, [want], "settings.update patches");
}

// ── run ──────────────────────────────────────────────────────────────────────

const server = await createServer({
  root: WEBUI,
  configFile: resolve(WEBUI, "vite.config.ts"),
  logLevel: "error",
  server: { port: Number(process.env.E2E_PORT ?? 5188), strictPort: false, host: "127.0.0.1" },
});
await server.listen();
const baseURL = server.resolvedUrls.local[0].replace(/\/$/, "");
const { chromium } = await loadPlaywright();
const browser = await chromium.launch({ headless: true });

console.log(`Settings E2E against ${baseURL}`);

try {
  // 1. Every page and subview renders cleanly, in light and dark.
  for (const theme of ["light", "dark"]) {
    for (const p of [...PAGES, ...SUBVIEWS]) {
      await test(`${p.id} renders without errors (${theme})`, async () => {
        const o = await open(browser, `?settings=${p.id}`, { theme });
        try {
          await settle(o.page);
          assert.equal(await heading(o.page), p.heading);
          assert.equal(await o.page.evaluate(() => document.documentElement.classList.contains(`theme-${new URLSearchParams(location.search).get("theme")}`)), true, "theme pinned");
          if (p.back) assert.match(await o.page.locator(".sl-back").innerText(), new RegExp(p.back));
          await assertNoScreenErrors(o.page, p.id);
          assertClean(o.errors, p.id);
        } finally {
          await o.close();
        }
      });
    }
  }

  // 2. The sidebar is six flat pages; subviews open from Dictation and come back.
  await test("sidebar lists six pages and subviews return to Dictation", async () => {
    const o = await open(browser, "?settings=dictation");
    try {
      const labels = await o.page.locator(".sl-side-pages button .nav-l").allInnerTexts();
      assert.deepEqual(labels, ["General", "Dictation", "Meetings", "Indicator", "AI", "Privacy"]);
      for (const p of PAGES) {
        await o.page.locator(".sl-side-pages button", { hasText: new RegExp(`^${p.heading}$`) }).click();
        await o.page.waitForFunction((h) => document.querySelector(".scr-head h1")?.firstChild?.textContent?.trim() === h, p.heading, { timeout: 10_000 });
      }
      await o.page.locator(".sl-side-pages button", { hasText: /^Dictation$/ }).click();
      await o.page.locator("#sec-vocabulary").click();
      await o.page.waitForFunction(() => document.querySelector(".scr-head h1")?.firstChild?.textContent?.trim() === "Vocabulary", null, { timeout: 10_000 });
      await o.page.locator(".sl-back").click();
      await o.page.waitForFunction(() => document.querySelector(".scr-head h1")?.firstChild?.textContent?.trim() === "Dictation", null, { timeout: 10_000 });
      assertClean(o.errors, "sidebar");
    } finally {
      await o.close();
    }
  });

  // 3. Legacy deep links land on the right page and open Advanced when needed.
  const LEGACY = [
    { q: "?settings=overview", heading: "General" },
    { q: "?settings", heading: "General" },
    { q: "?settings=writing", heading: "Dictation", anchor: "sec-writing-style" },
    { q: "?settings=memos", heading: "Dictation", anchor: "sec-memos" },
    { q: "?settings=commands", heading: "AI", anchor: "sec-voice-commands" },
    { q: "?settings=mcp", heading: "AI", anchor: "sec-ai-apps" },
    { q: "?settings=account", heading: "General", anchor: "sec-help" },
    { q: "?settings=diagnostics", heading: "General", anchor: "sec-diagnostic-report", advanced: true },
    { q: "?settings=labs", heading: "General", anchor: "sec-labs", advanced: true },
    { q: "?settings=models", heading: "Speech Models" },
    { q: "?settings=dictionary", heading: "Vocabulary" },
    { q: "?settings=writing&anchor=smart-links", heading: "Dictation", anchor: "smart-links", advanced: true },
    { q: "?settings=privacy&anchor=sec-telemetry", heading: "Privacy", anchor: "sec-telemetry", advanced: true },
  ];
  for (const l of LEGACY) {
    await test(`legacy ${l.q} lands on ${l.heading}${l.anchor ? ` #${l.anchor}` : ""}`, async () => {
      const o = await open(browser, l.q);
      try {
        assert.equal(await heading(o.page), l.heading);
        if (l.anchor) await assertRevealed(o.page, l.anchor);
        if (l.advanced) {
          const open = await o.page.evaluate((id) => document.getElementById(id)?.closest("details.sl-adv")?.open ?? null, l.anchor);
          assert.equal(open, true, "Advanced expanded");
        }
        await settle(o.page);
        assertClean(o.errors, l.q);
      } finally {
        await o.close();
      }
    });
  }

  await test("?platform=win opens Labs in General › Advanced with the Windows copy", async () => {
    const o = await open(browser, "?settings=labs&platform=win");
    try {
      assert.equal(await o.page.evaluate(() => document.documentElement.classList.contains("platform-win")), true);
      assert.equal(await heading(o.page), "General");
      await assertRevealed(o.page, "sec-labs");
      const labsText = await o.page.locator("#sec-labs").innerText();
      assert.match(labsText, /Smart meeting auto-stop/);
      assert.match(labsText, /Additional indicators/);
      assert.match(labsText, /Glass Circle/);
      assert.doesNotMatch(labsText, /Clear glass pill/);
      await settle(o.page);
      assertClean(o.errors, "platform=win");
    } finally {
      await o.close();
    }
  });

  // 4. Search: "/" focuses it, Enter opens the first hit and its Advanced.
  for (const s of [
    { query: "telemetry", heading: "Privacy", anchor: "sec-telemetry" },
    { query: "diagnostic report", heading: "General", anchor: "sec-diagnostic-report" },
    { query: "smart links", heading: "Dictation", anchor: "smart-links" },
  ]) {
    await test(`search "${s.query}" → Enter opens ${s.heading} › Advanced`, async () => {
      const o = await open(browser, "?settings=meetings");
      try {
        await o.page.locator("body").click({ position: { x: 900, y: 10 } });
        await o.page.keyboard.press("/");
        const focused = await o.page.evaluate(() => document.activeElement?.closest?.(".side") != null && document.activeElement?.tagName === "INPUT");
        assert.equal(focused, true, "/ focuses the Settings search");
        await o.page.keyboard.type(s.query);
        const hit = o.page.locator(".sl-side-group", { hasText: "Sections" });
        await hit.waitFor({ state: "visible" });
        assert.match(await hit.innerText(), /Advanced/, "search labels Advanced hits");
        await o.page.keyboard.press("Enter");
        await o.page.waitForFunction((h) => document.querySelector(".scr-head h1")?.firstChild?.textContent?.trim() === h, s.heading, { timeout: 10_000 });
        await assertRevealed(o.page, s.anchor);
        assertClean(o.errors, `search ${s.query}`);
      } finally {
        await o.close();
      }
    });
  }

  // 5. Key controls send exact patches.
  const seg = (page, group, option) => page.locator(`[role="group"][aria-label="${group}"]`).getByRole("button", { name: option, exact: true });

  await test("Dictation › Hold/Toggle sends hotkeyMode", async () => {
    const o = await open(browser, "?settings=dictation");
    try {
      await settle(o.page);
      await clearLog(o.page);
      await seg(o.page, "Activation mode", "Toggle").click();
      await expectPatch(o.page, { hotkeyMode: "toggle" });
      await clearLog(o.page);
      await seg(o.page, "Activation mode", "Hold").click();
      await expectPatch(o.page, { hotkeyMode: "hold" });
      assertClean(o.errors, "hold/toggle");
    } finally {
      await o.close();
    }
  });

  await test("Meetings › Start preset sends all four keys", async () => {
    const o = await open(browser, "?settings=meetings");
    try {
      await settle(o.page);
      await clearLog(o.page);
      await seg(o.page, "Start", "Automatically").click();
      await expectPatch(o.page, { meetingJoinPromptEnabled: true, meetingAutoStartEnabled: true, meetingAutoStopEnabled: true, meetingUseCalendarHints: true });
      assert.equal(await seg(o.page, "Start", "Automatically").getAttribute("aria-pressed"), "true");
      await clearLog(o.page);
      await seg(o.page, "Start", "Off").click();
      await expectPatch(o.page, { meetingJoinPromptEnabled: false, meetingAutoStartEnabled: false, meetingAutoStopEnabled: false, meetingUseCalendarHints: false });
      assertClean(o.errors, "start preset");
    } finally {
      await o.close();
    }
  });

  await test("Meetings › After a meeting preset sends both keys", async () => {
    const o = await open(browser, "?settings=meetings");
    try {
      await settle(o.page);
      await clearLog(o.page);
      await seg(o.page, "After a meeting", "Open notes").click();
      await expectPatch(o.page, { meetingAutoOpenEnhancedNotes: true, meetingAutoOpenFloatingNotes: false });
      await clearLog(o.page);
      await seg(o.page, "After a meeting", "Do nothing").click();
      await expectPatch(o.page, { meetingAutoOpenEnhancedNotes: false, meetingAutoOpenFloatingNotes: false });
      assertClean(o.errors, "after a meeting");
    } finally {
      await o.close();
    }
  });

  await test("Privacy › Keep audio recordings and Help improve Resonant send merged patches", async () => {
    const o = await open(browser, "?settings=privacy");
    try {
      await settle(o.page);
      await clearLog(o.page);
      await seg(o.page, "Keep audio recordings", "Off").click();
      await expectPatch(o.page, { saveAudioEnabled: false, meetingSaveAudio: false });
      await clearLog(o.page);
      await seg(o.page, "Help improve Resonant", "Off").click();
      await expectPatch(o.page, { analyticsEnabled: false, crashDiagnosticsEnabled: false });
      await clearLog(o.page);
      await seg(o.page, "Help improve Resonant", "On").click();
      await expectPatch(o.page, { analyticsEnabled: true, crashDiagnosticsEnabled: true });
      await clearLog(o.page);
      const hipaaSwitch = o.page.getByRole("switch", { name: "HIPAA mode" });
      await hipaaSwitch.click();
      await expectPatch(o.page, { hipaaMode: true });
      await clearLog(o.page);
      await hipaaSwitch.click();
      await expectPatch(o.page, { hipaaMode: false });
      assertClean(o.errors, "privacy");
    } finally {
      await o.close();
    }
  });

  await test("General › Advanced › Labs flag sends its key", async () => {
    const o = await open(browser, "?settings=labs");
    try {
      await assertRevealed(o.page, "sec-labs");
      await settle(o.page);
      await clearLog(o.page);
      const sw = o.page.getByRole("switch", { name: "Clear glass pill" });
      const before = (await sw.getAttribute("aria-checked")) === "true";
      await sw.click();
      await expectPatch(o.page, { glassPillClearGlass: !before });
      assertClean(o.errors, "labs");
    } finally {
      await o.close();
    }
  });

  // 6. Tooltips show at once, with no transition delay.
  await test("tooltips are instant (transition-delay 0s)", async () => {
    const o = await open(browser, "?settings=dictation");
    try {
      await settle(o.page);
      const trigger = o.page.locator("[data-tip]:visible").first();
      await trigger.hover();
      const tip = o.page.locator(".tip-float");
      await tip.waitFor({ state: "visible", timeout: 500 });
      const delays = await tip.evaluate((el) => {
        const cs = getComputedStyle(el);
        return [cs.transitionDelay, cs.animationDelay];
      });
      for (const d of delays) assert.match(d, /^0s(, 0s)*$/);
      const segDelay = await o.page.locator(".set-seg-btn").first().evaluate((el) => getComputedStyle(el).transitionDelay);
      assert.match(segDelay, /^0s(, 0s)*$/);
      assertClean(o.errors, "tooltips");
    } finally {
      await o.close();
    }
  });

  // 7. With the sidebar showing there is no way "back" to draw: no eyebrow, no breadcrumb.
  await test("no Back-to-settings eyebrow or breadcrumb while the sidebar shows", async () => {
    for (const p of PAGES) {
      const o = await open(browser, `?settings=${p.id}`);
      try {
        await settle(o.page);
        assert.ok(await o.page.locator(".sl-side-pages").isVisible(), "sidebar visible");
        assert.equal(await o.page.locator(".scr-head .scr-back").count(), 0, `${p.id}: no back eyebrow`);
        const head = await o.page.locator(".scr-head").first().innerText();
        assert.doesNotMatch(head, /Back to settings|Back to Home|Settings\s*\/|Settings\s*›/i, `${p.id}: no breadcrumb`);
        assertClean(o.errors, `${p.id} head`);
      } finally {
        await o.close();
      }
    }
  });

  await test("⌘, opens General first", async () => {
    const o = await open(browser, "?settings=privacy");
    try {
      await settle(o.page);
      await o.page.locator("body").click({ position: { x: 900, y: 10 } });
      await o.page.keyboard.press(process.platform === "darwin" ? "Meta+Comma" : "Control+Comma");
      await o.page.waitForFunction(() => document.querySelector(".scr-head h1")?.firstChild?.textContent?.trim() === "General", null, { timeout: 10_000 });
      assertClean(o.errors, "cmd-comma");
    } finally {
      await o.close();
    }
  });

  // 8. The keyboard is back in Dictation: the trigger pressed in, chords light on hover.
  await test("Dictation shows the keyboard with the trigger key lit", async () => {
    const o = await open(browser, "?settings=dictation");
    try {
      await settle(o.page);
      const kb = o.page.locator(".trig-kb .kb-panel");
      await kb.waitFor({ state: "visible", timeout: 10_000 });
      assert.equal(await kb.locator('.key[data-id="fn"][data-on]').count(), 1, "fn pressed in");
      assert.equal(await kb.locator(".key[data-on]").count(), 1, "only the trigger is pressed");
      await o.page.locator('.trig-chord[data-chord="memo"]').hover();
      await o.page.waitForFunction(() => document.querySelector('.trig-kb .kb-panel .key[data-id="control"][data-on]') != null, null, { timeout: 2_000 });
      assert.equal(await kb.locator('.key[data-id="fn"][data-on]').count(), 1, "memo keeps fn");
      await o.page.locator('.trig-chord[data-chord="hands-free"]').hover();
      await o.page.waitForFunction(() => document.querySelector('.trig-kb .kb-panel .key[data-id="space"][data-on]') != null, null, { timeout: 2_000 });
      await o.page.mouse.move(5, 890);
      await o.page.waitForFunction(() => document.querySelectorAll(".trig-kb .kb-panel .key[data-on]").length === 1, null, { timeout: 2_000 });
      const memoCaps = await o.page.locator("#sec-memos .keys .key").count();
      assert.ok(memoCaps >= 2, "memo shortcut shows keycaps");
      assertClean(o.errors, "keyboard");
    } finally {
      await o.close();
    }
  });

  await test("?platform=win shows keycaps without a Mac keyboard corner", async () => {
    const o = await open(browser, "?settings=dictation&platform=win");
    try {
      await settle(o.page);
      assert.equal(await o.page.locator(".trig-kb .kb-panel").count(), 0);
      assert.ok(await o.page.locator(".trig-kb .trig-kb-caps .key").first().isVisible());
      assertClean(o.errors, "keyboard win");
    } finally {
      await o.close();
    }
  });

  // 9. Indicator shows the real filmed clips, themed, still under Reduce Motion, none on Windows.
  const clipState = (page) =>
    page.locator("img.mu-clip").first().evaluate(async (img) => {
      if (!img.complete) await new Promise((r) => img.addEventListener("load", r, { once: true }));
      return { src: img.getAttribute("src"), w: img.naturalWidth, theme: img.dataset.theme, clip: img.dataset.clip };
    });

  for (const theme of ["light", "dark"]) {
    await test(`Indicator plays the real ${theme} GIF`, async () => {
      const o = await open(browser, "?settings=indicators", { theme });
      try {
        await o.page.locator("img.mu-clip").first().waitFor({ state: "visible", timeout: 10_000 });
        const c = await clipState(o.page);
        assert.ok(c.w > 0, "GIF decoded");
        assert.match(c.src, new RegExp(`/indicators/[\\w-]+\\.${theme}\\.(gif|png)$`));
        assert.equal(c.theme, theme);
        await o.page.locator(".mu-state", { hasText: "Words" }).click();
        await o.page.waitForFunction(() => document.querySelector("img.mu-clip")?.getAttribute("src")?.includes("live-words"), null, { timeout: 5_000 });
        const words = await clipState(o.page);
        assert.ok(words.w > 0, "live-words decoded");
        assert.match(words.src, new RegExp(`live-words\\.${theme}\\.gif$`));
        const html = await o.page.content();
        assert.doesNotMatch(html, /data:image\/gif/, "no inlined GIFs");
        assertClean(o.errors, `indicator ${theme}`);
      } finally {
        await o.close();
      }
    });
  }

  await test("Indicator shows the still poster under Reduce Motion", async () => {
    const o = await open(browser, "?settings=indicators", { theme: "dark", reducedMotion: "reduce" });
    try {
      await o.page.locator("img.mu-clip").first().waitFor({ state: "visible", timeout: 10_000 });
      const c = await clipState(o.page);
      assert.ok(c.w > 0);
      assert.match(c.src, /\.dark\.png$/);
      assert.equal(o.requests.some((u) => /\/indicators\/.*\.gif/.test(u)), false, "no GIF requested");
      assertClean(o.errors, "reduced motion");
    } finally {
      await o.close();
    }
  });

  await test("?platform=win asks for no indicator clips", async () => {
    const o = await open(browser, "?settings=indicators&platform=win");
    try {
      await settle(o.page);
      assert.equal(await o.page.locator("img.mu-clip").count(), 0);
      assert.deepEqual(o.requests.filter((u) => u.includes("/indicators/")), []);
      assertClean(o.errors, "indicator win");
    } finally {
      await o.close();
    }
  });

  await test("Indicator › Show words as you speak sends its key", async () => {
    const o = await open(browser, "?settings=indicators");
    try {
      await settle(o.page);
      await clearLog(o.page);
      const sw = o.page.getByRole("switch", { name: "Show words as you speak" });
      const before = (await sw.getAttribute("aria-checked")) === "true";
      await sw.click();
      await expectPatch(o.page, { liveTranscriptPreviewEnabled: !before });
      assertClean(o.errors, "live words");
    } finally {
      await o.close();
    }
  });

  // 10. Child controls only show while their switch is on.
  const openAdvanced = async (page) => {
    await page.locator("details.sl-adv > summary").first().click();
    await page.waitForFunction(() => document.querySelector("details.sl-adv")?.open === true);
  };

  await test("General: Sound volume follows Feedback sounds; no fake Home toggle", async () => {
    const o = await open(browser, "?settings=general");
    try {
      await settle(o.page);
      await openAdvanced(o.page);
      const volume = o.page.locator('input[aria-label="Sound volume"]');
      assert.equal(await volume.count(), 1, "volume while sounds are on");
      const sidebar = await o.page.locator("#sec-sidebar").innerText();
      assert.doesNotMatch(sidebar, /^Home$/m, "no Home row");
      assert.match(sidebar, /Home is always there/);
      await clearLog(o.page);
      await o.page.getByRole("switch", { name: "Feedback sounds" }).click();
      await expectPatch(o.page, { soundsEnabled: false });
      await o.page.waitForFunction(() => !document.querySelector('input[aria-label="Sound volume"]'), null, { timeout: 2_000 });
      await clearLog(o.page);
      await o.page.getByRole("switch", { name: "Feedback sounds" }).click();
      await expectPatch(o.page, { soundsEnabled: true });
      const text = await o.page.locator(".set-page").innerText();
      assert.doesNotMatch(text, /Sparkle/);
      assertClean(o.errors, "sounds");
    } finally {
      await o.close();
    }
  });

  await test("Meetings: webhook URL and secret show only while the webhook is on", async () => {
    const o = await open(browser, "?settings=meetings");
    try {
      await settle(o.page);
      await openAdvanced(o.page);
      assert.equal(await o.page.getByLabel("Webhook URL", { exact: true }).count(), 0);
      assert.equal(await o.page.getByLabel("Webhook signing secret").count(), 0);
      await clearLog(o.page);
      await o.page.getByRole("switch", { name: "Send webhook after meetings" }).click();
      await expectPatch(o.page, { meetingWebhookEnabled: true });
      await o.page.getByLabel("Webhook URL", { exact: true }).waitFor({ state: "visible", timeout: 2_000 });
      assert.equal(await o.page.getByLabel("Webhook signing secret").count(), 1);
      await clearLog(o.page);
      await o.page.getByRole("switch", { name: "Send webhook after meetings" }).click();
      await expectPatch(o.page, { meetingWebhookEnabled: false });
      assertClean(o.errors, "webhook");
    } finally {
      await o.close();
    }
  });

  await test("Privacy: adding excluded apps shows only while ambient context is on", async () => {
    const o = await open(browser, "?settings=privacy");
    try {
      await settle(o.page);
      await openAdvanced(o.page);
      const bundle = o.page.getByLabel("Bundle ID to exclude");
      assert.equal(await bundle.count(), 1, "shown while on");
      const removable = () => o.page.locator('.wr-links-list button[aria-label^="Remove "]').count();
      const savedBefore = await removable();
      await clearLog(o.page);
      await o.page.getByRole("switch", { name: "Ambient local context" }).click();
      await expectPatch(o.page, { ambientContextEnabled: false });
      await o.page.waitForFunction(() => !document.querySelector('input[aria-label="Bundle ID to exclude"]'), null, { timeout: 2_000 });
      // Apps already excluded stay listed, so they can still be removed.
      assert.equal(await removable(), savedBefore);
      assertClean(o.errors, "ambient");
    } finally {
      await o.close();
    }
  });

  // 11. Speech Models says which languages, and sends you to Dictation to change them.
  await test("Speech Models shows a one-line language summary linking to Dictation", async () => {
    const o = await open(browser, "?settings=speech-models");
    try {
      await settle(o.page);
      const row = o.page.locator("#sec-model-languages .sl-nav-row");
      await row.waitFor({ state: "visible" });
      assert.equal(await o.page.locator(".set-page select[aria-label*='anguage']").count(), 0, "no language dropdowns here");
      await row.click();
      await o.page.waitForFunction(() => document.querySelector(".scr-head h1")?.firstChild?.textContent?.trim() === "Dictation", null, { timeout: 10_000 });
      await assertRevealed(o.page, "sec-languages");
      assertClean(o.errors, "speech models languages");
    } finally {
      await o.close();
    }
  });

  // 12. No sparkle or star icons anywhere in Settings.
  await test("no sparkle or star icons in Settings", async () => {
    for (const p of [...PAGES, ...SUBVIEWS]) {
      const o = await open(browser, `?settings=${p.id}`);
      try {
        await settle(o.page);
        const hits = await o.page.evaluate(() =>
          [...document.querySelectorAll(".set-page, .sl-shell")].map((n) => n.innerHTML).join("").match(/sparkle|icon-star|✨|★|☆/gi) ?? [],
        );
        assert.deepEqual(hits, [], `${p.id}: sparkle or star`);
      } finally {
        await o.close();
      }
    }
  });
} finally {
  await browser.close();
  await server.close();
}

const failed = results.filter((r) => !r.ok);
console.log(`\n${results.length - failed.length}/${results.length} passed`);
if (failed.length) {
  for (const f of failed) console.log(`  ✗ ${f.name}`);
  process.exit(1);
}
