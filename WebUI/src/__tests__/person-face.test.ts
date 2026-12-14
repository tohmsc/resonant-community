// @vitest-environment jsdom
import { act, createElement, Fragment } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";

const PHOTO = "data:image/svg+xml;utf8,<svg xmlns='http://www.w3.org/2000/svg'/>";
const SITE = "data:image/png;base64,iVBORw0KGgo=";
const PEOPLE: Record<string, string> = {
  "nik@speedinvest.com": PHOTO,
  "pchen@personal.dev": PHOTO,
};
const DOMAINS: Record<string, string> = { "northwind-labs.io": SITE };

const calls: { method: string; params: unknown }[] = [];

const callMock = vi.fn().mockImplementation(async (method: string, params: { emails?: string[]; domains?: string[] }) => {
  calls.push({ method, params });
  const source = method === "icons.people" ? PEOPLE : method === "icons.domains" ? DOMAINS : {};
  const keys = params.emails ?? params.domains ?? [];
  return Object.fromEntries(keys.filter((k) => k in source).map((k) => [k, source[k]]));
});

vi.mock("../bridge", async () => {
  const actual = await vi.importActual<typeof import("../bridge")>("../bridge");
  return {
    ...actual,
    call: callMock,
  };
});

const { PersonFace } = await import("../components/PersonFace");
const { invalidatePersonPhotos, NEGATIVE_TTL_MS } = await import("../components/faceIcons");
const { faceDomains, faceEmails, faceMark, FACE_MOTIFS, FACE_TONES, pickLogo } = await import("../components/faceIdentity");
const { VoiceMergeSettings } = await import("../screens/settings/VoiceMergeSettings");

Object.assign(globalThis, { IS_REACT_ACT_ENVIRONMENT: true });

let root: Root;
let host: HTMLDivElement;

beforeAll(() => {
  // jsdom never loads images or draws to canvas: let site icons "load" and measure as inset.
  class LoadingImage {
    onload: (() => void) | null = null;
    onerror: (() => void) | null = null;
    set src(_v: string) { queueMicrotask(() => this.onload?.()); }
  }
  vi.stubGlobal("Image", LoadingImage);
  vi.spyOn(HTMLCanvasElement.prototype, "getContext").mockReturnValue(null);
});

beforeEach(() => {
  calls.length = 0;
  host = document.createElement("div");
  document.body.appendChild(host);
  root = createRoot(host);
});

afterEach(() => {
  act(() => root.unmount());
  host.remove();
});

type Props = Parameters<typeof PersonFace>[0];

async function render(...faces: Props[]) {
  await act(async () => {
    root.render(createElement(Fragment, null, ...faces.map((p, i) => createElement(PersonFace, { key: i, ...p }))));
  });
  // One animation frame for the batch, then the RPC and the fit measurement settle.
  await act(async () => { await new Promise((r) => setTimeout(r, 40)); });
  return [...host.querySelectorAll<HTMLElement>(".face")];
}

describe("PersonFace tier 1 — person photo", () => {
  it("shows the icons.people photo full-bleed and beats the company logo", async () => {
    const [face] = await render({ name: "Nik", email: "nik@speedinvest.com", companyDomain: "stripe.com" });
    expect(face?.className).toContain("face-photo");
    expect(face?.className).toContain("fill");
    expect(face?.querySelector("img")?.getAttribute("src")).toBe(PHOTO);
    expect(face?.querySelector(".mark")).toBeNull();
  });

  it("finds the photo through a merged alias email (normalised) over the primary's Stripe logo", async () => {
    const [face] = await render({ name: "Paula Chen", email: "p.chen@stripe.com", aliasEmails: ["  PChen@Personal.dev "] });
    expect(face?.className).toContain("face-photo");
    expect(face?.querySelector("img")?.getAttribute("src")).toBe(PHOTO);
  });

  it("batches every face in a list into one icons.people call", async () => {
    await render(
      { name: "A", email: "a1@batch-one.dev" },
      { name: "B", email: "b1@batch-two.dev", aliasEmails: ["b2@batch-two.dev"] },
      { name: "C", email: null },
    );
    const peopleCalls = calls.filter((c) => c.method === "icons.people");
    expect(peopleCalls).toHaveLength(1);
    expect(peopleCalls[0]?.params).toEqual({ emails: ["a1@batch-one.dev", "b1@batch-two.dev", "b2@batch-two.dev"] });
  });
});

describe("PersonFace tier 2 — company logo", () => {
  it("renders the Stripe glyph for paula@stripe.com when there is no photo", async () => {
    const [face] = await render({ name: "Paula Chen", email: "paula@stripe.com", letters: 2 });
    expect(face?.className).toContain("face-logo");
    expect(face?.dataset.logo).toBe("Stripe");
    expect(face?.querySelector("svg.mark path")?.getAttribute("d")).toBeTruthy();
    expect(face?.querySelector("img")).toBeNull();
    expect(calls.some((c) => c.method === "icons.domains")).toBe(false);
  });

  it("uses the filed company domain for a name-only speaker", async () => {
    const [face] = await render({ name: "Sam", email: null, companyDomain: "www.Stripe.com" });
    expect(face?.dataset.logo).toBe("Stripe");
  });

  it("falls back to the cached site icon from icons.domains for other work domains", async () => {
    const [face] = await render({ name: "Dana", email: "dana@northwind-labs.io" });
    expect(face?.className).toContain("face-site");
    expect(face?.querySelector("img")?.getAttribute("src")).toBe(SITE);
    expect(calls.filter((c) => c.method === "icons.domains")).toEqual([{ method: "icons.domains", params: { domains: ["northwind-labs.io"] } }]);
  });

  it("ignores personal mail domains when picking a company", () => {
    expect(faceDomains(faceEmails("a@gmail.com", ["b@acme.com", "A@GMAIL.com"]), "outlook.com")).toEqual(["acme.com"]);
    expect(pickLogo(["acme.com"])).toBeNull();
    expect(pickLogo(["acme.com", "eng.stripe.com"])?.name).toBe("Stripe");
  });
});

describe("PersonFace tier 3 — seeded default mark", () => {
  it("draws a mark with initials for personal email and name-only speakers", async () => {
    const [gmail, nameOnly] = await render(
      { name: "Alex Chen", email: "alex.chen@gmail.com", letters: 2 },
      { name: "Lena Ortiz", email: null, letters: 2 },
    );
    for (const face of [gmail, nameOnly]) {
      expect(face?.className).toContain("face-mark");
      expect(face?.querySelector("svg")?.getAttribute("aria-hidden")).toBe("true");
      expect(face?.querySelector("img")).toBeNull();
    }
    expect(gmail?.textContent).toBe("AC");
    expect(gmail?.getAttribute("aria-label")).toBe("Alex Chen");
    expect(nameOnly?.textContent).toBe("LO");
    expect(nameOnly?.title).toBe("Lena Ortiz");
  });

  it("is stable for the same seed, case-insensitively, and survives a rename", async () => {
    const [a, b, c] = await render(
      { name: "Alex Chen", email: "alex@acme.com", seed: "alex@acme.com" },
      { name: "Alex C.", email: null, seed: "ALEX@acme.com" },
      { name: "Alex", email: "alex@acme.com" },
    );
    const look = (el: HTMLElement | undefined) => [el?.dataset.tone, el?.dataset.motif, el?.querySelector("svg")?.innerHTML];
    expect(look(b)).toEqual(look(a));
    expect(look(c)).toEqual(look(a));
    expect(faceMark("alex@acme.com")).toEqual(faceMark("alex@acme.com"));
  });

  it("gives different people visibly different marks", async () => {
    const seeds = Array.from({ length: 48 }, (_, i) => `person-${i}@example.org`);
    const looks = new Set(seeds.map((s) => JSON.stringify(faceMark(s))));
    expect(looks.size).toBeGreaterThan(30);
    expect(new Set(seeds.map((s) => faceMark(s).tone)).size).toBe(FACE_TONES);
    expect(new Set(seeds.map((s) => faceMark(s).motif)).size).toBe(FACE_MOTIFS.length);

    const [x, y] = await render(
      { name: "Alex Chen", email: "alex.chen@gmail.com" },
      { name: "Lena Ortiz", email: null },
    );
    expect(x?.querySelector("svg")?.outerHTML === y?.querySelector("svg")?.outerHTML && x?.dataset.tone === y?.dataset.tone).toBe(false);
  });
});

describe("PersonFace batching & invalidation", () => {
  it("does not cache null on transient icons.people errors and retries cleanly", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    callMock.mockRejectedValueOnce(new Error("transient bridge failure"));
    const [firstTry] = await render({ name: "Nik", email: "nik@retry-test.com" });
    expect(firstTry?.className).toContain("face-mark");
    expect(warn).toHaveBeenCalledTimes(1);

    PEOPLE["nik@retry-test.com"] = PHOTO;
    try {
      await act(async () => { root.unmount(); });
      root = createRoot(host);
      const [secondTry] = await render({ name: "Nik", email: "nik@retry-test.com" });
      expect(secondTry?.className).toContain("face-photo");
      expect(secondTry?.querySelector("img")?.getAttribute("src")).toBe(PHOTO);
    } finally {
      delete PEOPLE["nik@retry-test.com"];
      warn.mockRestore();
    }
  });

  it("re-queries mounted faces when invalidatePersonPhotos is called", async () => {
    const [initial] = await render({ name: "Sam", email: "sam@invalidate-test.com" });
    expect(initial?.className).toContain("face-mark");
    expect(calls.filter((c) => c.method === "icons.people")).toHaveLength(1);

    PEOPLE["sam@invalidate-test.com"] = PHOTO;
    try {
      await act(async () => { invalidatePersonPhotos(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 40)); });
      const peopleCalls = calls.filter((c) => c.method === "icons.people");
      expect(peopleCalls).toHaveLength(2);
      const updated = host.querySelector<HTMLElement>(".face");
      expect(updated?.className).toContain("face-photo");
      expect(updated?.querySelector("img")?.getAttribute("src")).toBe(PHOTO);
    } finally {
      delete PEOPLE["sam@invalidate-test.com"];
    }
  });

  it("chunks batches larger than 64 keys without dropping tail entries", async () => {
    const tailEmail = "user-69@chunk-test.dev";
    PEOPLE[tailEmail] = PHOTO;
    try {
      const props = Array.from({ length: 70 }, (_, i) => ({
        name: `User ${i}`,
        email: `user-${i}@chunk-test.dev`,
      }));
      const faces = await render(...props);
      const peopleCalls = calls.filter((c) => c.method === "icons.people");
      expect(peopleCalls).toHaveLength(2);
      expect(peopleCalls[0]?.params).toMatchObject({ emails: expect.arrayContaining(["user-0@chunk-test.dev"]) });
      const lengths = peopleCalls.map((c) => {
        const p = c.params;
        return typeof p === "object" && p !== null && "emails" in p && Array.isArray(p.emails) ? p.emails.length : -1;
      });
      expect(lengths).toEqual([64, 6]);
      expect(faces[69]?.className).toContain("face-photo");
    } finally {
      delete PEOPLE[tailEmail];
    }
  });

  it("expires negative cache entries and retries while a face stays mounted", async () => {
    const email = "temp-miss@retry-ttl.dev";
    vi.useFakeTimers();
    try {
      await act(async () => {
        root.render(createElement(PersonFace, { name: "Temp Miss", email }));
      });
      await act(async () => { await vi.advanceTimersByTimeAsync(50); });
      const initialFace = host.querySelector<HTMLElement>(".face");
      expect(initialFace?.className).toContain("face-mark");
      expect(calls.filter((c) => c.method === "icons.people")).toHaveLength(1);

      // Within TTL: negative entry is reused and timer has not fired yet.
      PEOPLE[email] = PHOTO;
      await act(async () => { await vi.advanceTimersByTimeAsync(NEGATIVE_TTL_MS / 2); });
      expect(host.querySelector<HTMLElement>(".face")?.className).toContain("face-mark");
      expect(calls.filter((c) => c.method === "icons.people")).toHaveLength(1);

      // Past TTL without remounting: retry timer runs, re-queries icons.people, and updates the mounted face.
      await act(async () => { await vi.advanceTimersByTimeAsync(NEGATIVE_TTL_MS / 2 + 100); });
      expect(calls.filter((c) => c.method === "icons.people")).toHaveLength(2);
      const updatedFace = host.querySelector<HTMLElement>(".face");
      expect(updatedFace?.className).toContain("face-photo");
      expect(updatedFace?.querySelector("img")?.getAttribute("src")).toBe(PHOTO);
    } finally {
      delete PEOPLE[email];
      vi.useRealTimers();
    }
  });

  it("notifies an already-mounted face when another mount resolves its photo", async () => {
    const email = "shared-peer@notify-test.dev";
    vi.useFakeTimers();
    try {
      await act(async () => {
        root.render(createElement(Fragment, null, createElement(PersonFace, { key: "first", name: "Shared Peer", email })));
      });
      await act(async () => { await vi.advanceTimersByTimeAsync(50); });
      const firstFaceNode = host.querySelector<HTMLElement>(".face");
      expect(firstFaceNode?.className).toContain("face-mark");

      // Advance past expiry without firing timers and mount a second peer; first instance keeps its DOM node & updates.
      vi.setSystemTime(Date.now() + NEGATIVE_TTL_MS + 100);
      PEOPLE[email] = PHOTO;
      await act(async () => {
        root.render(createElement(
          Fragment,
          null,
          createElement(PersonFace, { key: "first", name: "Shared Peer", email }),
          createElement(PersonFace, { key: "second", name: "Shared Peer", email }),
        ));
      });
      await act(async () => { await vi.advanceTimersByTimeAsync(50); });
      const faces = [...host.querySelectorAll<HTMLElement>(".face")];
      expect(faces).toHaveLength(2);
      expect(faces[0]?.className).toContain("face-photo");
      expect(faces[1]?.className).toContain("face-photo");
    } finally {
      delete PEOPLE[email];
      vi.useRealTimers();
    }
  });

  it("rearns retry when a 60s retry call rejects while a face stays mounted", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const email = "retry-reject@backoff-test.dev";
    vi.useFakeTimers();
    try {
      await act(async () => {
        root.render(createElement(PersonFace, { name: "Backoff Retry", email }));
      });
      await act(async () => { await vi.advanceTimersByTimeAsync(50); });
      expect(host.querySelector<HTMLElement>(".face")?.className).toContain("face-mark");
      expect(calls.filter((c) => c.method === "icons.people")).toHaveLength(1);

      // 60s retry rejects: mounted face rearms another retry rather than getting stuck.
      callMock.mockImplementationOnce(async (method: string, params: unknown) => {
        calls.push({ method, params });
        throw new Error("still offline");
      });
      await act(async () => { await vi.advanceTimersByTimeAsync(NEGATIVE_TTL_MS + 100); });
      expect(calls.filter((c) => c.method === "icons.people")).toHaveLength(2);
      expect(warn).toHaveBeenCalledTimes(1);
      expect(host.querySelector<HTMLElement>(".face")?.className).toContain("face-mark");

      // Next 60s retry resolves when online and upgrades the mounted face.
      PEOPLE[email] = PHOTO;
      await act(async () => { await vi.advanceTimersByTimeAsync(NEGATIVE_TTL_MS + 100); });
      expect(calls.filter((c) => c.method === "icons.people")).toHaveLength(3);
      expect(host.querySelector<HTMLElement>(".face")?.className).toContain("face-photo");
      expect(host.querySelector("img")?.getAttribute("src")).toBe(PHOTO);
    } finally {
      delete PEOPLE[email];
      warn.mockRestore();
      vi.useRealTimers();
    }
  });

  it("deduplicates overlapping in-flight requests across consecutive frames and updates both mounts", async () => {
    const email = "inflight-dedup@shared-test.dev";
    let resolveInFlight!: (res: Record<string, string>) => void;
    const deferred = new Promise<Record<string, string>>((resolve) => {
      resolveInFlight = resolve;
    });
    callMock.mockImplementationOnce(async (method: string, params: unknown) => {
      calls.push({ method, params });
      return await deferred;
    });
    vi.useFakeTimers();
    try {
      // Frame 1: first face starts icons.people and leaves it in flight.
      await act(async () => {
        root.render(createElement(
          Fragment,
          null,
          createElement(PersonFace, { key: "m1", name: "Dedup One", email }),
        ));
      });
      await act(async () => { await vi.advanceTimersByTimeAsync(30); });
      expect(calls.filter((c) => c.method === "icons.people")).toHaveLength(1);

      // Frame 2 (while Frame 1 is still in flight): second mount joins listeners without issuing a duplicate RPC.
      await act(async () => {
        root.render(createElement(
          Fragment,
          null,
          createElement(PersonFace, { key: "m1", name: "Dedup One", email }),
          createElement(PersonFace, { key: "m2", name: "Dedup Two", email }),
        ));
      });
      await act(async () => { await vi.advanceTimersByTimeAsync(30); });
      expect(calls.filter((c) => c.method === "icons.people")).toHaveLength(1);

      // Resolve in-flight request: both mounted faces show the photo cleanly.
      await act(async () => {
        resolveInFlight({ [email]: PHOTO });
        await Promise.resolve();
      });
      const faces = [...host.querySelectorAll<HTMLElement>(".face")];
      expect(faces).toHaveLength(2);
      expect(faces[0]?.className).toContain("face-photo");
      expect(faces[1]?.className).toContain("face-photo");
    } finally {
      vi.useRealTimers();
    }
  });

  it("clears mounted VoiceMergeSettings suggestions immediately when voice.suggestionsChanged arrives", async () => {
    const suggestionOverview = {
      contactsAuthorized: true,
      voiceprints: [],
      suggestions: [{
        id: "sg-1",
        recommendedPrimaryKey: "a@x.com",
        confidence: 0.9,
        confidenceTier: "high",
        acousticSimilarity: null,
        reasons: ["Same Contacts card"],
        members: [
          { key: "a@x.com", displayName: "Alex", email: "a@x.com", hasVoiceprint: false, speechSeconds: 0, meetingCount: 1, isPrimaryRecommended: true, similarityToPrimary: null, aliasEmails: [], sampleCount: 0 },
          { key: "b@x.com", displayName: "Alex B", email: "b@x.com", hasVoiceprint: false, speechSeconds: 0, meetingCount: 1, isPrimaryRecommended: false, similarityToPrimary: null, aliasEmails: [], sampleCount: 0 },
        ],
        pairwise: [],
      }],
    };
    callMock.mockImplementationOnce(async (method: string, params: unknown) => {
      calls.push({ method, params });
      return suggestionOverview;
    });
    let resolveReload!: (value: { suggestions: []; voiceprints: []; contactsAuthorized: boolean }) => void;
    const pendingReload = new Promise<{ suggestions: []; voiceprints: []; contactsAuthorized: boolean }>((resolve) => {
      resolveReload = resolve;
    });
    callMock.mockImplementationOnce(async (method: string, params: unknown) => {
      calls.push({ method, params });
      return await pendingReload;
    });

    await act(async () => {
      root.render(createElement(VoiceMergeSettings, { voice: null }));
    });
    await act(async () => { await new Promise((r) => setTimeout(r, 20)); });
    expect(host.querySelector("#sec-possible-duplicate-profiles")).not.toBeNull();

    // Push invalidation before reload completes: stale card disappears synchronously and triggers reload.
    await act(async () => {
      window.__resonantPush?.("voice.suggestionsChanged", null);
    });
    expect(host.querySelector("#sec-possible-duplicate-profiles")).toBeNull();
    expect(calls.filter((c) => c.method === "voice.mergeSuggestions")).toHaveLength(2);

    await act(async () => {
      resolveReload({ suggestions: [], voiceprints: [], contactsAuthorized: false });
      await new Promise((r) => setTimeout(r, 20));
    });
    expect(host.querySelector("#sec-possible-duplicate-profiles")).toBeNull();
  });

  it("chunks icons.domains requests to 48 domains matching DomainIconFetcher", async () => {
    const tailDomain = "domain-54.example.org";
    DOMAINS[tailDomain] = SITE;
    try {
      const props = Array.from({ length: 55 }, (_, i) => ({
        name: `Co ${i}`,
        email: `user@domain-${i}.example.org`,
      }));
      const faces = await render(...props);
      const domainCalls = calls.filter((c) => c.method === "icons.domains");
      expect(domainCalls).toHaveLength(2);
      const lengths = domainCalls.map((c) => {
        const p = c.params;
        return typeof p === "object" && p !== null && "domains" in p && Array.isArray(p.domains) ? p.domains.length : -1;
      });
      expect(lengths).toEqual([48, 7]);
      expect(faces[54]?.className).toContain("face-site");
      expect(faces[54]?.querySelector("img")?.getAttribute("src")).toBe(SITE);
    } finally {
      delete DOMAINS[tailDomain];
    }
  });

  it("lets wordmark-only brands like zoom.us fall through to icons.domains instead of hollow initials", async () => {
    expect(pickLogo(["zoom.us"])).toBeNull();
    DOMAINS["zoom.us"] = SITE;
    try {
      const [zoomFace] = await render({ name: "Sam Zoom", email: "sam@zoom.us" });
      expect(zoomFace?.className).toContain("face-site");
      expect(zoomFace?.querySelector("img")?.getAttribute("src")).toBe(SITE);
      expect(calls.filter((c) => c.method === "icons.domains")).toHaveLength(1);
    } finally {
      delete DOMAINS["zoom.us"];
    }
  });
});
