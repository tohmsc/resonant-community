import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, describe, expect, it } from "vitest";
import {
  canonicalCompanyId,
  companyMatchesRuleValue,
  computeCompanyProjectDropImpact,
  currentTagMutationGen,
  diffAddedTags,
  enqueueAutoTag,
  enqueueTagEdit,
  findCompanyProjectRule,
  formatAutoFolderSummary,
  getItemTags,
  getProjectMeetings,
  graphemeCount,
  groupCompaniesByProject,
  hasPendingTagEdits,
  LARGE_IMPACT_THRESHOLD,
  MAX_TAG_LENGTH,
  meetingDestination,
  meetingTagTip,
  mergeTagLists,
  normalizeTag,
  reconcileSnapshotTags,
  resetTagQueue,
  suggestMeetingTags,
  TOPIC_TAG_RULES,
  topicTags,
  validateTag,
  type MeetingDestination,
} from "../organization";
import type { CompanySummary, FeedItem, FilingRuleDTO, FolderSummary, Suggestion } from "../bridge";

// Where a meeting lives (automatic company folders, its folder, a suggested
// folder) and the tag helpers shared by the Organize popover, the meeting rows,
// the meeting page and the mock bridge.

const co = (domain: string, name: string): CompanySummary => ({ domain, name, count: 3, people: 2, lastAt: "2026-11-26T10:00:00Z" });
const SPEEDINVEST = co("speedinvest.com", "Speedinvest");
const OLDENDORFF = co("oldendorff.com", "Oldendorff");
const LINEAR = co("linear.app", "Linear");
const STRIPE = co("stripe.com", "Stripe");
const COMPANIES = [SPEEDINVEST, OLDENDORFF, LINEAR, STRIPE];

const FOLDERS: FolderSummary[] = [
  { id: "customers", name: "Customers", count: 2, builtIn: true },
  { id: "f-speed", name: "Speedinvest", count: 1 },
];

type Item = Pick<FeedItem, "people" | "folderIds" | "suggestions" | "companyIds">;
const person = (email: string | null, name: string | null = null) => ({ name, email });
const folderSugg = (folderID: string, name: string, reason = "2 meetings with acme.com are here"): Suggestion => ({ kind: "folder", folderID, name, reason });

const dest = (over: Partial<MeetingDestination> = {}): MeetingDestination => ({ companies: [], folder: null, suggestion: null, ...over });

describe("meetingDestination", () => {
  it("is empty for a missing item", () => {
    expect(meetingDestination(undefined, FOLDERS, COMPANIES)).toEqual(dest());
    expect(meetingDestination(null, FOLDERS, COMPANIES)).toEqual(dest());
  });

  it("matches external companies from attendee domains, ignoring personal and own domains", () => {
    const item: Item = {
      people: [person("nik@speedinvest.com"), person("me@supercenter.app"), person("x@gmail.com"), person(null, "No Email")],
    };
    expect(meetingDestination(item, FOLDERS, COMPANIES).companies).toEqual([SPEEDINVEST]);
  });

  it("orders companies by attendees in this meeting, then by name (MeetingAutoFiler's tie-breaker)", () => {
    const item: Item = {
      people: [
        person("paula@stripe.com"),
        person("sara@linear.app"),
        person("lena@oldendorff.com"),
        person("marc@oldendorff.com"),
      ],
    };
    expect(meetingDestination(item, FOLDERS, COMPANIES).companies.map((c) => c.name)).toEqual(["Oldendorff", "Linear", "Stripe"]);
  });

  it("matches email domains case-insensitively", () => {
    const item: Item = { people: [person("Nik@SpeedInvest.COM ")] };
    expect(meetingDestination(item, FOLDERS, COMPANIES).companies).toEqual([SPEEDINVEST]);
  });

  it("resolves the meeting's folder and only suggests while it is unfiled", () => {
    const filed: Item = { people: [], folderIds: ["customers"], suggestions: [folderSugg("f-speed", "Speedinvest")] };
    expect(meetingDestination(filed, FOLDERS, COMPANIES)).toEqual(dest({ folder: FOLDERS[0] }));

    const unfiled: Item = { people: [], folderIds: [], suggestions: [folderSugg("f-speed", "Speedinvest")] };
    expect(meetingDestination(unfiled, FOLDERS, COMPANIES).suggestion?.folderID).toBe("f-speed");
  });

  it("never suggests a new folder or a folder that no longer exists", () => {
    const item: Item = {
      people: [],
      suggestions: [
        { kind: "newFolder", folderID: null, name: "Globex", reason: "People from globex.com are in this meeting" },
        folderSugg("gone", "Deleted"),
      ],
    };
    expect(meetingDestination(item, FOLDERS, COMPANIES).suggestion).toBeNull();
  });

  it("treats an unknown folder id as no folder", () => {
    expect(meetingDestination({ people: [], folderIds: ["gone"] }, FOLDERS, COMPANIES).folder).toBeNull();
  });

  it("uses resolved companyIds when present, including linked Gmail, secondary domain, domainless custom companies, and excluded empties", () => {
    const acme: CompanySummary = {
      id: "co_dom_acme.com",
      domain: "acme.com",
      domains: ["acme.com", "acme.io"],
      name: "Acme",
      count: 4,
      people: 3,
      lastAt: "2026-11-26T10:00:00Z",
    };
    const beta: CompanySummary = {
      id: "co_custom_beta",
      domain: "",
      domains: [],
      name: "Beta",
      count: 2,
      people: 1,
      lastAt: "2026-11-26T10:00:00Z",
    };
    const allCompanies = [acme, beta, ...COMPANIES];

    // Linked Gmail attendee resolved by Swift into Acme.
    const linkedGmail: Item = {
      people: [person("ana@gmail.com")],
      companyIds: ["co_dom_acme.com"],
    };
    expect(meetingDestination(linkedGmail, FOLDERS, allCompanies).companies).toEqual([acme]);

    // Secondary corporate domain resolved by Swift into Acme.
    const secondaryDomain: Item = {
      people: [person("ben@acme.io")],
      companyIds: ["co_dom_acme.com"],
    };
    expect(meetingDestination(secondaryDomain, FOLDERS, allCompanies).companies).toEqual([acme]);

    // Custom domainless company.
    const domainless: Item = {
      people: [person("pat@gmail.com")],
      companyIds: ["co_custom_beta"],
    };
    expect(meetingDestination(domainless, FOLDERS, allCompanies).companies).toEqual([beta]);

    // Excluded corporate attendee -> Swift sends `companyIds: []`, must NOT fall back to attendee domain.
    const excluded: Item = {
      people: [person("cara@acme.com")],
      companyIds: [],
    };
    expect(meetingDestination(excluded, FOLDERS, allCompanies).companies).toEqual([]);
  });
});

describe("formatAutoFolderSummary", () => {
  it("names one, two, or two-plus-more automatic folders", () => {
    expect(formatAutoFolderSummary(dest({ companies: [SPEEDINVEST] }))).toBe("Auto folder: Speedinvest");
    expect(formatAutoFolderSummary(dest({ companies: [SPEEDINVEST, OLDENDORFF] }))).toBe("Auto folders: Speedinvest, Oldendorff");
    expect(formatAutoFolderSummary(dest({ companies: [OLDENDORFF, LINEAR, STRIPE] }))).toBe("Auto folders: Oldendorff, Linear +1");
    expect(formatAutoFolderSummary(dest({ companies: [OLDENDORFF, LINEAR, STRIPE, SPEEDINVEST] }))).toBe("Auto folders: Oldendorff, Linear +2");
  });

  it("falls back to the manual folder, then the suggested folder, then nothing", () => {
    expect(formatAutoFolderSummary(dest({ companies: [SPEEDINVEST], folder: FOLDERS[0] }))).toBe("Auto folder: Speedinvest");
    expect(formatAutoFolderSummary(dest({ folder: FOLDERS[0] }))).toBe("Folder: Customers");
    expect(formatAutoFolderSummary(dest({ suggestion: folderSugg("customers", "Customers") }))).toBe("Suggested folder: Customers");
    expect(formatAutoFolderSummary(dest())).toBeNull();
  });
});

describe("meetingTagTip", () => {
  const auto = dest({ companies: [SPEEDINVEST] });

  it("says where the meeting goes and what click and right-click do", () => {
    expect(meetingTagTip(auto)).toBe("Auto folder: Speedinvest · Click to organize · Right-click to auto-tag");
    expect(meetingTagTip(dest())).toBe("No auto folder · Click to organize · Right-click to auto-tag");
    expect(meetingTagTip(dest({ folder: FOLDERS[0] }))).toBe("Folder: Customers · Click to organize · Right-click to auto-tag");
  });

  it("reports honestly what a right-click auto-tag did", () => {
    expect(meetingTagTip(auto, { kind: "added", tags: ["investor", "roadmap"] })).toBe("Added #investor, #roadmap · Auto folder: Speedinvest");
    expect(meetingTagTip(dest(), { kind: "added", tags: ["investor"] })).toBe("Added #investor");
    expect(meetingTagTip(auto, { kind: "none" })).toBe("No new tags found · Auto folder: Speedinvest");
    expect(meetingTagTip(auto, { kind: "added", tags: [] })).toBe("No new tags found · Auto folder: Speedinvest");
    expect(meetingTagTip(dest(), { kind: "none" })).toBe("No new tags found");
    expect(meetingTagTip(auto, { kind: "error" })).toBe("Couldn’t auto-tag · Auto folder: Speedinvest");
  });

  it("is never the ⋯ menu's accessible name", () => {
    for (const fb of [null, { kind: "none" } as const, { kind: "error" } as const]) expect(meetingTagTip(auto, fb)).not.toBe("Organize");
  });
});

describe("tag lists", () => {
  it("normalises a tag like Swift's TagStore", () => {
    expect(normalizeTag("##  Q4   planning ")).toBe("Q4 planning");
    expect(normalizeTag("#")).toBe("");
  });

  it("merges without case-insensitive duplicates, keeping existing tags first", () => {
    expect(mergeTagLists(["Hiring", "q4"], ["#hiring", "roadmap", " Q4 ", "", "#"])).toEqual(["Hiring", "q4", "roadmap"]);
    expect(mergeTagLists([], ["a", "A", "b"])).toEqual(["a", "b"]);
  });

  it("enforces Swift's 40-character tag cap using grapheme clusters", () => {
    const exact = "a".repeat(MAX_TAG_LENGTH);
    const over = "a".repeat(MAX_TAG_LENGTH + 1);
    const twentyOneEmoji = "😀".repeat(21); // 42 UTF-16 code units, 21 grapheme clusters
    const fortyOneEmoji = "😀".repeat(41);
    const zwjFamily = "👨‍👩‍👧‍👦".repeat(40);
    expect(graphemeCount(twentyOneEmoji)).toBe(21);
    expect(graphemeCount(zwjFamily)).toBe(40);
    expect(validateTag(exact)).toEqual({ ok: true, tag: exact });
    expect(validateTag(over)).toEqual({ ok: false, reason: "tooLong" });
    expect(validateTag(twentyOneEmoji)).toEqual({ ok: true, tag: twentyOneEmoji });
    expect(validateTag(zwjFamily)).toEqual({ ok: true, tag: zwjFamily });
    expect(validateTag(fortyOneEmoji)).toEqual({ ok: false, reason: "tooLong" });
    expect(validateTag("  #  ")).toEqual({ ok: false, reason: "empty" });
    expect(mergeTagLists([twentyOneEmoji], ["b", over, fortyOneEmoji])).toEqual([twentyOneEmoji, "b"]);
  });

  it("finds what auto-tag added (case-insensitive, in the new order)", () => {
    expect(diffAddedTags(["onboarding"], ["onboarding", "hiring", "release"])).toEqual(["hiring", "release"]);
    expect(diffAddedTags(["Hiring"], ["hiring"])).toEqual([]);
    expect(diffAddedTags([], [])).toEqual([]);
    expect(diffAddedTags([], ["a", "A"])).toEqual(["a"]);
  });
});

describe("serialized tag queue", () => {
  afterEach(() => resetTagQueue());

  it("chains rapid edits onto the latest tag set when the first write is delayed", async () => {
    const writes: string[][] = [];
    let releaseFirst!: () => void;
    const firstGate = new Promise<void>((r) => { releaseFirst = r; });

    const p1 = enqueueTagEdit("m1", ["onboarding"], (cur) => mergeTagLists(cur, ["roadmap"]), async (next) => {
      writes.push(next);
      await firstGate;
    });
    const p2 = enqueueTagEdit("m1", ["onboarding"], (cur) => mergeTagLists(cur, ["investor"]), async (next) => {
      writes.push(next);
    });

    expect(hasPendingTagEdits("m1")).toBe(true);
    releaseFirst();
    const [r1, r2] = await Promise.all([p1, p2]);
    expect(r1.ok).toBe(true);
    expect(r2.ok).toBe(true);
    expect(writes).toEqual([
      ["onboarding", "roadmap"],
      ["onboarding", "roadmap", "investor"],
    ]);
    expect(hasPendingTagEdits("m1")).toBe(false);
  });

  it("rolls back a failed first write without discarding a queued second edit", async () => {
    const writes: string[][] = [];
    const p1 = enqueueTagEdit("m1", ["onboarding"], (cur) => mergeTagLists(cur, ["roadmap"]), async (next) => {
      writes.push(next);
      throw new Error("disk full");
    });
    const p2 = enqueueTagEdit("m1", ["onboarding"], (cur) => mergeTagLists(cur, ["investor"]), async (next) => {
      writes.push(next);
    });

    const [r1, r2] = await Promise.all([p1, p2]);
    expect(r1.ok).toBe(false);
    expect(r2.ok).toBe(true);
    expect(r2.tags).toEqual(["onboarding", "investor"]);
    expect(writes).toEqual([
      ["onboarding", "roadmap"],
      ["onboarding", "investor"],
    ]);
  });

  it("serializes auto-tag behind in-flight tag edits", async () => {
    const order: string[] = [];
    let releaseSet!: () => void;
    const gate = new Promise<void>((r) => { releaseSet = r; });

    const pSet = enqueueTagEdit("m1", [], (cur) => mergeTagLists(cur, ["roadmap"]), async () => {
      order.push("set:start");
      await gate;
      order.push("set:end");
    });
    const pAuto = enqueueAutoTag("m1", [], async () => {
      order.push("auto");
      return { ok: true, tags: ["roadmap", "investor"] };
    });

    releaseSet();
    const [, autoRes] = await Promise.all([pSet, pAuto]);
    expect(order).toEqual(["set:start", "set:end", "auto"]);
    expect(autoRes.ok && autoRes.added).toEqual(["investor"]);
  });

  it("preserves a confirmed write when a second edit starts before the snapshot refreshes", async () => {
    const writes: string[][] = [];
    const staleSnapshot: string[] = [];
    const staleGen = currentTagMutationGen();

    const r1 = await enqueueTagEdit("m1", staleSnapshot, (cur) => mergeTagLists(cur, ["a"]), async (next) => {
      writes.push(next);
    });
    expect(r1.ok).toBe(true);
    expect(hasPendingTagEdits("m1")).toBe(false);

    // An older snapshot fetched before write #1 must not erase "a".
    reconcileSnapshotTags([{ id: "m1", tags: [] }], staleGen);
    expect(getItemTags("m1", staleSnapshot)).toEqual(["a"]);

    // Second edit starts after write #1 completed, still seeing the stale empty snapshot.
    const r2 = await enqueueTagEdit("m1", staleSnapshot, (cur) => mergeTagLists(cur, ["b"]), async (next) => {
      writes.push(next);
    });
    expect(r2.ok).toBe(true);
    expect(writes).toEqual([["a"], ["a", "b"]]);

    // An authoritative snapshot captured after write #2 reconciles cleanly.
    const freshGen = currentTagMutationGen();
    reconcileSnapshotTags([{ id: "m1", tags: ["A", "b"] }], freshGen);
    expect(getItemTags("m1", ["A", "b"])).toEqual(["A", "b"]);
  });
});

describe("suggestMeetingTags", () => {
  it("matches Swift's topic keywords from the title and notes", () => {
    expect(suggestMeetingTags("Candidate interview debrief", "Strong candidate for the design role.")).toEqual(["hiring", "design"]);
    expect(suggestMeetingTags("Investor update — Q4", "")).toEqual(["roadmap", "investor"]);
  });

  it("keeps rule order and caps at three", () => {
    expect(suggestMeetingTags("", "crash in pricing, hiring a designer for the figma redesign, standup, q4 roadmap")).toEqual(["bug", "pricing", "hiring"]);
    expect(suggestMeetingTags("", "crash pricing hire figma", [], 2)).toEqual(["bug", "pricing"]);
  });

  it("leaves out tags the meeting already has (case-insensitive) and fills from later rules", () => {
    expect(suggestMeetingTags("", "crash in pricing while hiring, then the design review", ["Bug", "#pricing"])).toEqual(["hiring", "design"]);
  });

  it("matches whole words only, keeping hyphenated words (stand-up)", () => {
    expect(suggestMeetingTags("", "We discussed debugging, the pricey shipment and enterprises.")).toEqual([]);
    expect(suggestMeetingTags("Stand-up", "")).toEqual(["standup"]);
    expect(suggestMeetingTags("", "Daily — blockers?")).toEqual(["standup"]);
  });

  it("returns nothing for empty text", () => {
    expect(suggestMeetingTags("", "")).toEqual([]);
    expect(topicTags("   ", "\n")).toEqual([]);
  });

  it("returns lowercase tags", () => {
    expect(suggestMeetingTags("PRICING REVIEW", "")).toEqual(["pricing"]);
  });
});

describe("topic rules stay in sync with Swift", () => {
  it("mirrors OrganizationSuggester.topicAutoTagRules exactly", () => {
    const swift = readFileSync(resolve(dirname(fileURLToPath(import.meta.url)), "../../../Sources/Resonant/Features/Organization/OrganizationSuggester.swift"), "utf8");
    const block = swift.slice(swift.indexOf("static let topicAutoTagRules"));
    const body = block.slice(block.indexOf("= ["), block.indexOf("\n    ]") + 6);
    const rules = [...body.matchAll(/\("([a-z]+)",\s*\[([^\]]*)\]\)/g)].map((m) => [m[1], [...m[2]!.matchAll(/"([^"]+)"/g)].map((k) => k[1])]);
    expect(rules.length).toBe(10);
    expect(rules).toEqual(TOPIC_TAG_RULES.map(([tag, kws]) => [tag, [...kws]]));
  });
});

describe("company-to-project grouping and drop impact", () => {
  const vcsFolder: FolderSummary = { id: "f-vc", name: "VCs", count: 2 };
  const portfolioFolder: FolderSummary = { id: "f-port", name: "Portfolio", count: 1 };
  const manualFolder: FolderSummary = { id: "f-manual", name: "Manual", count: 1 };
  const testFolders: FolderSummary[] = [vcsFolder, portfolioFolder, manualFolder];

  const sequoia: CompanySummary = { id: "co_dom_sequoia.com", domain: "sequoia.com", name: "Sequoia", count: 6, people: 2, lastAt: "2026-12-01T10:00:00Z" };
  const a16z: CompanySummary = { id: "co_custom_a16z", domain: "a16z.com", domains: ["a16z.com", "a16zcrypto.com"], name: "a16z", count: 3, people: 2, lastAt: "2026-12-02T10:00:00Z" };
  const ungroupedCo: CompanySummary = { domain: "acme.com", name: "Acme", count: 1, people: 1, lastAt: "2026-11-30T10:00:00Z" };

  it("resolves canonical company IDs and matches bare domains, aliases, and custom IDs", () => {
    expect(canonicalCompanyId(ungroupedCo)).toBe("co_dom_acme.com");
    expect(canonicalCompanyId(a16z)).toBe("co_custom_a16z");
    expect(companyMatchesRuleValue(sequoia, "sequoia.com")).toBe(true);
    expect(companyMatchesRuleValue(sequoia, "CO_DOM_SEQUOIA.COM")).toBe(true);
    expect(companyMatchesRuleValue(a16z, "co_custom_a16z")).toBe(true);
    expect(companyMatchesRuleValue(a16z, "a16zcrypto.com")).toBe(true);
    expect(companyMatchesRuleValue(a16z, "co_dom_a16zcrypto.com")).toBe(true);
    expect(companyMatchesRuleValue(a16z, "linear.app")).toBe(false);
  });

  it("nests attributed companies under live projects while preserving sidebar order", () => {
    const testRules: FilingRuleDTO[] = [
      { id: "r1", folderId: "f-vc", kind: "company", value: "sequoia.com" },
      { id: "r2", folderId: "f-deleted", kind: "company", value: "co_dom_acme.com" },
    ];
    const grouped = groupCompaniesByProject([a16z, sequoia, ungroupedCo], testRules, testFolders);
    expect(grouped.byFolderId.get("f-vc")?.map((c) => c.name)).toEqual(["Sequoia"]);
    expect(grouped.byFolderId.has("f-deleted")).toBe(false);
    expect(grouped.ungrouped.map((c) => c.name)).toEqual(["a16z", "Acme"]);
    expect(findCompanyProjectRule(ungroupedCo, testRules, new Set(testFolders.map((f) => f.id)))).toBeNull();
  });

  it("computes unfiled, rule-moved, manual-kept, person-rule-kept, and LARGE_IMPACT_THRESHOLD counts", () => {
    const makeMtg = (id: string, over: Partial<FeedItem> = {}): FeedItem => ({
      id,
      kind: "meeting",
      title: `Mtg ${id}`,
      text: "",
      date: "2026-12-01T10:00:00Z",
      appName: "Zoom",
      bundleId: null,
      url: null,
      durationSeconds: 600,
      wordCount: 50,
      companyIds: ["co_dom_sequoia.com"],
      people: [person("partner@sequoia.com", "Partner")],
      folderIds: [],
      ...over,
    });

    const testRules: FilingRuleDTO[] = [
      { id: "r-seq", folderId: "f-vc", kind: "company", value: "co_dom_sequoia.com" },
      { id: "r-vip", folderId: "f-manual", kind: "person", value: "vip@sequoia.com" },
    ];

    const fourUnfiledItems: FeedItem[] = [
      makeMtg("m1"),
      makeMtg("m2"),
      makeMtg("m3"),
      makeMtg("m4", { folderIds: ["f-vc"], filedReason: "rule" }), // rule-filed in previous project f-vc
      makeMtg("m5", { folderIds: ["f-manual"] }), // manually filed elsewhere -> kept
      makeMtg("m6", { folderIds: ["f-vc"], filedReason: null }), // manually filed in f-vc -> kept on move!
      makeMtg("m7", { folderIds: [], people: [person("vip@sequoia.com", "VIP")] }), // conflicts with person rule
      makeMtg("m8", { folderIds: ["f-port"] }), // already in target f-port
    ];

    const smallImpact = computeCompanyProjectDropImpact({
      company: sequoia,
      targetFolderId: "f-port",
      items: fourUnfiledItems,
      rules: testRules,
      folders: testFolders,
    });
    expect(smallImpact.previousFolderId).toBe("f-vc");
    expect(smallImpact.unfiledCount).toBe(3);
    expect(smallImpact.ruleMovedCount).toBe(1);
    expect(smallImpact.totalAffectedCount).toBe(4);
    expect(smallImpact.keptManualCount).toBe(2);
    expect(smallImpact.keptPersonRuleCount).toBe(1);
    expect(smallImpact.alreadyInTargetCount).toBe(1);
    expect(smallImpact.isLargeImpact).toBe(false);

    const largeImpact = computeCompanyProjectDropImpact({
      company: sequoia,
      targetFolderId: "f-port",
      items: [...fourUnfiledItems, makeMtg("m9")],
      rules: testRules,
      folders: testFolders,
    });
    expect(LARGE_IMPACT_THRESHOLD).toBe(5);
    expect(largeImpact.totalAffectedCount).toBe(5);
    expect(largeImpact.isLargeImpact).toBe(true);
  });

  it("matches name-only person rules when computing protected meetings in drop impact", () => {
    const namedOnlyPersonRule: FilingRuleDTO[] = [
      { id: "r-alex", folderId: "f-manual", kind: "person", value: "alex no-email" },
    ];
    const items: FeedItem[] = [
      {
        id: "m-named",
        kind: "meeting",
        title: "Named attendee meeting",
        text: "",
        date: "2026-12-01T10:00:00Z",
        appName: "Zoom",
        bundleId: null,
        url: null,
        durationSeconds: 600,
        wordCount: 50,
        companyIds: ["co_dom_sequoia.com"],
        people: [
          person("partner@sequoia.com", "Partner"),
          { name: "Alex No-Email", email: null },
        ],
        folderIds: [],
      },
    ];
    const impact = computeCompanyProjectDropImpact({
      company: sequoia,
      targetFolderId: "f-vc",
      items,
      rules: namedOnlyPersonRule,
      folders: testFolders,
    });
    expect(impact.keptPersonRuleCount).toBe(1);
    expect(impact.totalAffectedCount).toBe(0);
  });
});

describe("getProjectMeetings", () => {
  it("aggregates directly filed and historical rule-matched meetings only while respecting explicit No-Company exclusions", () => {
    const companies: CompanySummary[] = [
      { id: "co_dom_sequoia.com", domain: "sequoia.com", name: "Sequoia", count: 3, people: 1, lastAt: "2026-12-01T10:00:00Z" },
      {
        id: "co_custom_acme",
        domain: "acme.com",
        domains: ["acme.com", "acme.io"],
        name: "Acme",
        count: 2,
        people: 1,
        lastAt: "2026-12-01T11:00:00Z",
      },
    ];
    const rules: FilingRuleDTO[] = [
      { id: "r1", folderId: "f-vc", kind: "company", value: "co_dom_sequoia.com" },
      { id: "r2", folderId: "f-vc", kind: "company", value: "acme.io" },
      { id: "r3", folderId: "f-vc", kind: "person", value: "vip@other.org" },
      { id: "r4", folderId: "f-vc", kind: "series", value: "series-recurring-1" },
      { id: "r5", folderId: "f-vc", kind: "titleContains", value: "Demo Day" },
      { id: "r-other", folderId: "f-other", kind: "company", value: "other.com" },
    ];
    const makeItem = (id: string, over: Partial<FeedItem>): FeedItem => ({
      id,
      kind: "meeting",
      title: `Meeting ${id}`,
      text: "",
      date: "2026-12-01T10:00:00Z",
      appName: "Zoom",
      bundleId: null,
      url: null,
      durationSeconds: 600,
      wordCount: 100,
      people: [],
      tags: [],
      folderIds: [],
      ...over,
    });

    const items: FeedItem[] = [
      makeItem("dict-in-folder", { kind: "dictation", folderIds: ["f-vc"], title: "Demo Day note" }),
      makeItem("memo-in-folder", { kind: "memo", folderIds: ["f-vc"] }),
      makeItem("m-direct", { folderIds: ["f-vc"], companyIds: ["co_dom_sequoia.com"] }),
      makeItem("m-unfiled-co", { companyIds: ["co_dom_sequoia.com"], people: [person("a@sequoia.com", "A")] }),
      makeItem("m-custom-alias", { companyIds: ["co_custom_acme"], people: [person("b@acme.com", "B")] }),
      makeItem("m-excluded-noco", { companyIds: [], people: [person("a@sequoia.com", "Excluded Sequoia")] }),
      makeItem("m-person", { people: [person("vip@other.org", "VIP")] }),
      makeItem("m-series", { calendarEventID: "SERIES-RECURRING-1" }),
      makeItem("m-title", { title: "Q4 Demo Day Dry Run" }),
      makeItem("m-unrelated", { companyIds: ["co_dom_other.com"], folderIds: ["f-other"] }),
    ];

    const out = getProjectMeetings({
      folderId: "f-vc",
      items,
      rules,
      companies,
      selfEmails: new Set(["me@resonant.com"]),
    });

    expect(out.map((it) => it.id)).toEqual([
      "m-direct",
      "m-unfiled-co",
      "m-custom-alias",
      "m-person",
      "m-series",
      "m-title",
    ]);
  });
});
