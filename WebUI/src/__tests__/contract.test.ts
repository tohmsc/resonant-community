import { readdirSync, readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import { BRIDGE_METHODS, PUSH_EVENTS } from "../bridge";

// The Swift ⇄ TypeScript contract, read straight from the Swift sources.

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), "../../..");
const webMainDir = join(repoRoot, "Sources/Resonant/UI/WebMain");
const bundlePath = join(repoRoot, "Sources/Resonant/WebUIBundle/index.html");

/** The text between the braces of `enum <name>`, matching nested braces. */
function enumBody(source: string, name: string): string {
  const start = source.search(new RegExp(`\\benum ${name}\\b`));
  if (start < 0) throw new Error(`enum ${name} not found`);
  const open = source.indexOf("{", start);
  let depth = 0;
  for (let i = open; i < source.length; i++) {
    if (source[i] === "{") depth++;
    else if (source[i] === "}" && --depth === 0) return source.slice(open + 1, i);
  }
  throw new Error(`enum ${name} is not closed`);
}

function swiftRPCMethods(): string[] {
  const source = readFileSync(join(webMainDir, "WebUIBridge.swift"), "utf8");
  return [...enumBody(source, "RPCMethod").matchAll(/\bcase\s+\w+\s*=\s*"([^"]+)"/g)].map((m) => m[1]);
}

function swiftPushedEvents(): Set<string> {
  const names = new Set<string>();
  for (const file of readdirSync(webMainDir).filter((f) => f.endsWith(".swift"))) {
    const source = readFileSync(join(webMainDir, file), "utf8");
    for (const m of source.matchAll(/\b(?:push|deliver)\(\s*"([^"]+)"/g)) names.add(m[1]);
  }
  return names;
}

const sorted = (values: Iterable<string>) => [...values].sort();

describe("Swift ⇄ TypeScript bridge contract", () => {
  it("RPCMethod and BRIDGE_METHODS name exactly the same methods", () => {
    const swift = swiftRPCMethods();
    expect(swift.length).toBeGreaterThan(0);
    expect(new Set(swift).size).toBe(swift.length);
    expect(new Set(BRIDGE_METHODS).size).toBe(BRIDGE_METHODS.length);
    expect(sorted(swift)).toEqual(sorted(BRIDGE_METHODS));
  });

  it("Swift pushes every event in PUSH_EVENTS, and nothing else", () => {
    const swift = swiftPushedEvents();
    expect(new Set(PUSH_EVENTS).size).toBe(PUSH_EVENTS.length);
    for (const name of PUSH_EVENTS) expect(swift, `Swift never pushes ${name}`).toContain(name);
    expect(sorted(swift)).toEqual(sorted(PUSH_EVENTS));
  });
});

describe("shipped bundle", () => {
  const html = readFileSync(bundlePath, "utf8");

  it("contains no mock fixtures", () => {
    for (const fixture of ["nik@speedinvest.com", "lena@oldendorff.com", "MOCK_SNAPSHOT", "thomas@supercenter.app"]) {
      expect(html, `index.html ships mock fixture ${fixture}`).not.toContain(fixture);
    }
  });

  it("was built from the current bridge (no mock fallback)", () => {
    expect(html).toContain("Resonant native bridge unavailable");
  });
});
