import { describe, expect, it } from "vitest";
import type { FeedItem, VoiceMergeMemberDTO } from "../bridge";
import { mergeQuestion } from "../components/PersonMergeCard";
import { findOftenWithPeople } from "../screens/Entity";
import {
  clearSnapshotMergeSuggestions,
  expandPersonKeys,
  formatSpeech,
  identityNoticeMatchesPerson,
  keysIntersect,
  meetingHasPerson,
  personAliasIdentities,
  personIdentityKeys,
  resolveCompanyMembers,
  type IdentityNotice,
} from "../personIdentity";
import type { HomeSnapshot } from "../bridge";

const merged = {
  key: "alex@acme.com",
  email: "alex@acme.com",
  emails: ["alex@acme.com", "Alex@NewCo.com"],
  aliasKeys: ["alex@newco.com", "alex.chen@gmail.com"],
};

function meeting(id: string, emails: string[]): FeedItem {
  return {
    id, kind: "meeting", title: id, text: "", notesPreview: null, hasNotes: false, hasTranscript: false,
    date: "2026-12-10T10:00:00Z", appName: null, bundleId: null, url: null, durationSeconds: 60, wordCount: 0,
    people: emails.map((email) => ({ name: "Alex", email })),
  };
}

function member(key: string, displayName: string): VoiceMergeMemberDTO {
  return { key, displayName, email: key, hasVoiceprint: true, speechSeconds: 10, meetingCount: 1, isPrimaryRecommended: false };
}

describe("person identity", () => {
  it("collects every key and email, lowercased", () => {
    expect([...personIdentityKeys(merged)].sort()).toEqual(["alex.chen@gmail.com", "alex@acme.com", "alex@newco.com"]);
  });

  it("lists aliases without the primary, deduped case-insensitively", () => {
    expect(personAliasIdentities(merged)).toEqual(["Alex@NewCo.com", "alex.chen@gmail.com"]);
  });

  it("matches meetings under any merged email", () => {
    const keys = personIdentityKeys(merged);
    expect(meetingHasPerson(meeting("a", ["ALEX.CHEN@gmail.com"]), keys)).toBe(true);
    expect(meetingHasPerson(meeting("b", ["sam@acme.com"]), keys)).toBe(false);
  });

  it("excludes every merged identity from Often with", () => {
    const keys = personIdentityKeys(merged);
    const items = [meeting("a", ["alex@acme.com", "sam@x.com"]), meeting("b", ["alex@newco.com", "sam@x.com"])];
    const often = findOftenWithPeople(keys, items, [], new Set());
    expect(often.map((p) => [p.key, p.count])).toEqual([["sam@x.com", 2]]);
  });

  it("phrases the question with deduped names", () => {
    expect(mergeQuestion([member("a@x.com", "Alex Chen"), member("b@x.com", "Alex Chen")])).toBe("Are these 2 Alex Chen profiles the same person?");
    expect(mergeQuestion([member("a@x.com", "Alex Chen"), member("b@x.com", "Alex C."), member("c@x.com", "AC")])).toBe("Are Alex Chen, Alex C., and AC the same person?");
  });

  it("formats speech time", () => {
    expect(formatSpeech(41)).toBe("41s");
    expect(formatSpeech(142)).toBe("2m 22s");
    expect(formatSpeech(3900)).toBe("1h 5m");
  });

  it("resolves alias-represented company members to canonical key, name, and emails", () => {
    const people = [{
      ...merged,
      name: "Alex Chen",
      domain: "acme.com",
      companyId: "co_dom_acme.com",
      count: 3,
      lastAt: "2026-12-10T10:00:00Z",
    }];
    const rows = resolveCompanyMembers(
      [{ key: "alex@newco.com", name: "Alex C.", email: "alex@newco.com", domain: "newco.com", viaLink: true, count: 2 }],
      people,
      "co_dom_acme.com",
    );
    expect(rows).toEqual([{
      key: "alex@acme.com",
      name: "Alex Chen",
      email: "alex@acme.com",
      emails: ["alex@acme.com", "Alex@NewCo.com"],
      domain: "acme.com",
      viaLink: true,
      count: 2,
    }]);
  });

  it("strips mergeSuggestion from both people and hiddenPeople without mutating unrelated fields", () => {
    const sg = {
      id: "sg-1",
      recommendedPrimaryKey: "alex@acme.com",
      confidence: 0.9,
      confidenceTier: "high",
      acousticSimilarity: null,
      reasons: ["Same Contacts card"],
      members: [],
      pairwise: [],
    };
    const basePerson = {
      key: "alex@acme.com",
      name: "Alex Chen",
      email: "alex@acme.com",
      domain: "acme.com",
      count: 1,
      lastAt: "2026-12-10T10:00:00Z",
      mergeSuggestion: sg,
    };
    const snap = {
      firstName: "Thomas",
      wordsToday: 0,
      counts: { dictation: 0, meeting: 0, memo: 0 },
      items: [],
      people: [basePerson],
      hiddenPeople: [{ ...basePerson, key: "hidden@acme.com", email: "hidden@acme.com" }],
      isRecording: false,
      recordingStartedAt: null,
    } satisfies HomeSnapshot;
    const cleared = clearSnapshotMergeSuggestions(snap);
    expect(cleared.people?.[0]?.mergeSuggestion).toBeNull();
    expect(cleared.hiddenPeople?.[0]?.mergeSuggestion).toBeNull();
    expect(cleared.people?.[0]?.name).toBe("Alex Chen");
  });

  it("keeps explicit merged email aliases visible when a name-only primary borrows the email for display", () => {
    expect(
      personAliasIdentities({
        key: "alex chen",
        email: "alex@acme.com",
        emails: ["alex@acme.com"],
        aliasKeys: ["alex@acme.com"],
      }),
    ).toEqual(["alex@acme.com"]);
    expect(
      personAliasIdentities({
        key: "name:alex chen",
        email: "alex@acme.com",
        emails: ["alex@acme.com"],
        aliasKeys: ["alex@acme.com"],
      }),
    ).toEqual(["alex@acme.com"]);
  });

  it("expands and intersects identity keys across casing and name: variants", () => {
    expect(expandPersonKeys(["  Alex@Acme.COM ", "name:Alex Chen", "", null, undefined, "alex chen"])).toEqual([
      "alex@acme.com",
      "alex chen",
      "name:alex chen",
    ]);
    expect(keysIntersect(["Alex Chen"], ["name:alex chen"])).toBe(true);
    expect(keysIntersect(["alex@newco.com"], ["ALEX@NEWCO.COM", "alex@acme.com"])).toBe(true);
    expect(keysIntersect(["nik@speedinvest.com"], ["alex@acme.com", "alex@newco.com"])).toBe(false);
    expect(keysIntersect([], ["alex@acme.com"])).toBe(false);
  });

  it("matches identity notices only for scoped personKeys and never leaks to others", () => {
    const base: IdentityNotice = {
      id: 1,
      label: "Merged 2 profiles into Alex Chen",
      personKeys: expandPersonKeys(["alex@acme.com"]),
      surface: "person",
      origin: "card",
      suggestionId: "sg-1",
      kind: "merged",
      phase: "shown",
      durationMs: 6000,
      countdownSeq: 0,
      undoing: false,
    };
    expect(identityNoticeMatchesPerson(null, new Set(["alex@acme.com"]))).toBe(false);
    expect(identityNoticeMatchesPerson({ ...base, personKeys: [] }, new Set(["alex@acme.com"]))).toBe(false);
    expect(identityNoticeMatchesPerson(base, new Set(["alex@acme.com", "alex@newco.com"]))).toBe(true);
    expect(identityNoticeMatchesPerson(base, new Set(["nik@speedinvest.com"]))).toBe(false);
    expect(identityNoticeMatchesPerson({ ...base, personKeys: expandPersonKeys(["name:Alex Chen"]) }, new Set(["alex chen"]))).toBe(true);
  });
});
