import { useMemo, useState, type ReactNode } from "react";
import { Popover } from "@base-ui/react/popover";
import { call, type CompanySummary, type FeedItem, type PersonSummary } from "../bridge";
import { emailDomain, PersonFace } from "./PersonFace";
import { CompanyMark } from "./Organize";
import { Icons } from "./Icons";

const GENERIC_DOMAINS = new Set([
  "gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com", "msn.com",
  "icloud.com", "me.com", "mac.com", "yahoo.com", "ymail.com", "aol.com",
  "proton.me", "protonmail.com", "pm.me", "gmx.com", "gmx.de", "gmx.net", "web.de",
  "hey.com", "fastmail.com", "tuta.com", "tuta.io", "tutanota.com", "zoho.com",
  "mail.com", "yandex.com", "qq.com", "163.com", "duck.com",
  "resource.calendar.google.com", "group.calendar.google.com",
]);

function isGenericDomain(domain: string | null): boolean {
  if (!domain) return true;
  const d = domain.toLowerCase();
  return GENERIC_DOMAINS.has(d) || d.endsWith("calendar.google.com") || d.startsWith("yahoo.") || d.startsWith("hotmail.") || d.startsWith("outlook.");
}

export function normalizeDomainInput(raw: string): string | null {
  let d = raw.trim().toLowerCase();
  d = d.replace(/^https?:\/\//, "").split("/")[0] ?? "";
  if (d.startsWith("@")) d = d.slice(1);
  if (d.includes("@") || !d.includes(".") || /\s/.test(d) || d.length < 3) return null;
  if (d.startsWith("www.") && d.slice(4).includes(".")) d = d.slice(4);
  return d;
}

/** Popover for linking an existing person or raw email onto a company, with
 *  automatic two-step confirmation ("Only X" vs "Everyone @domain.com") when the
 *  person comes from another corporate domain. */
export function LinkPersonPopover({
  company,
  people,
  items,
  ownDomains,
  trigger,
  onLinked,
  open: controlledOpen,
  onOpenChange: controlledOnOpenChange,
}: {
  company: CompanySummary;
  people: PersonSummary[];
  items: FeedItem[];
  ownDomains: string[];
  trigger: ReactNode;
  onLinked: (summary: { label: string; undo?: () => Promise<boolean> }) => void;
  open?: boolean;
  onOpenChange?: (open: boolean) => void;
}) {
  const companyId = company.id || `co_dom_${company.domain}`;
  const normCompanyId = companyId.toLowerCase();
  const companyDomains = useMemo(
    () => new Set((company.domains?.length ? company.domains : [company.domain]).map((d) => d.toLowerCase())),
    [company.domain, company.domains]
  );
  const ownSet = useMemo(() => new Set(ownDomains.map((d) => d.toLowerCase())), [ownDomains]);

  const [internalOpen, setInternalOpen] = useState(false);
  const open = controlledOpen !== undefined ? controlledOpen : internalOpen;
  const setOpen = (next: boolean) => {
    controlledOnOpenChange?.(next);
    if (controlledOpen === undefined) setInternalOpen(next);
  };
  const [query, setQuery] = useState("");
  const [step2, setStep2] = useState<{ person: PersonSummary; domain: string; peopleCount: number; meetingCount: number } | null>(null);
  const [scopeChoice, setScopeChoice] = useState<"only" | "domain">("only");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const reset = () => {
    setQuery("");
    setStep2(null);
    setScopeChoice("only");
    setError(null);
  };

  // Meetings involving this company, to rank co-occurring people higher.
  const sharedMeetingCounts = useMemo(() => {
    const counts = new Map<string, number>();
    for (const it of items) {
      if (it.kind !== "meeting") continue;
      if (!(it.companyIds ?? []).includes(companyId)) continue;
      for (const p of it.people ?? []) {
        const email = p.email?.toLowerCase();
        if (email) counts.set(email, (counts.get(email) ?? 0) + 1);
      }
    }
    return counts;
  }, [items, companyId]);

  const candidates = useMemo(() => {
    const q = query.trim().toLowerCase();
    return people
      .filter((p) => !!p.email && p.companyId?.toLowerCase() !== normCompanyId)
      .filter((p) => !q || `${p.name} ${p.email ?? ""} ${p.domain ?? ""}`.toLowerCase().includes(q))
      .sort((a, b) => {
        if (q) {
          const aExact = a.email?.toLowerCase() === q ? 0 : 1;
          const bExact = b.email?.toLowerCase() === q ? 0 : 1;
          if (aExact !== bExact) return aExact - bExact;
        }
        const aNoCo = a.companyId ? 1 : 0;
        const bNoCo = b.companyId ? 1 : 0;
        if (aNoCo !== bNoCo) return aNoCo - bNoCo;
        const aGen = isGenericDomain(a.domain) ? 0 : 1;
        const bGen = isGenericDomain(b.domain) ? 0 : 1;
        if (aGen !== bGen) return aGen - bGen;
        const aShared = sharedMeetingCounts.get(a.email?.toLowerCase() ?? "") ?? 0;
        const bShared = sharedMeetingCounts.get(b.email?.toLowerCase() ?? "") ?? 0;
        if (aShared !== bShared) return bShared - aShared;
        return b.count - a.count || a.name.localeCompare(b.name);
      })
      .slice(0, 30);
  }, [people, normCompanyId, query, sharedMeetingCounts]);

  const trimmedEmail = query.trim().toLowerCase();
  const exactPerson = useMemo(
    () => (trimmedEmail ? people.find((p) => p.email?.toLowerCase() === trimmedEmail) ?? null : null),
    [people, trimmedEmail]
  );
  const exactMember = useMemo(
    () => (trimmedEmail ? company.members?.find((m) => m.email?.toLowerCase() === trimmedEmail) ?? null : null),
    [company.members, trimmedEmail]
  );
  const alreadyInCompany =
    (exactPerson !== null && exactPerson.companyId?.toLowerCase() === normCompanyId) || exactMember !== null;
  const isValidEmail = trimmedEmail.includes("@") && /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(trimmedEmail);
  const canFreeLink = isValidEmail && exactPerson === null && exactMember === null;

  const domainImpact = (domain: string) => {
    const matchedPeople = new Set<string>();
    const matchedMeetings = new Set<string>();
    for (const it of items) {
      if (it.kind !== "meeting") continue;
      for (const p of it.people ?? []) {
        if (emailDomain(p.email) === domain && p.email) {
          matchedPeople.add(p.email.toLowerCase());
          matchedMeetings.add(it.id);
        }
      }
    }
    return { peopleCount: matchedPeople.size, meetingCount: matchedMeetings.size };
  };

  const commitPersonOnly = async (email: string, name: string) => {
    setBusy(true);
    setError(null);
    try {
      const res = await call("org.setPersonCompany", { email, companyId, companyName: company.name });
      setOpen(false);
      reset();
      if (res.changed === false || !res.undo) {
        onLinked({ label: `${name} is already linked` });
        return;
      }
      const undoPayload = res.undo;
      onLinked({
        label: `${name} linked`,
        undo: async () => {
          const undoRes = await call("org.undoCompanyLink", undoPayload);
          return undoRes.changed !== false;
        },
      });
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  const commitDomainAlias = async (person: PersonSummary, domain: string) => {
    const email = person.email?.trim().toLowerCase() ?? "";
    setBusy(true);
    setError(null);
    try {
      const res = await call("org.addCompanyDomain", {
        companyId,
        domain,
        ...(email ? { email } : {}),
      });
      setOpen(false);
      reset();
      if (res.changed === false || !res.undo) {
        onLinked({ label: `${person.name} & @${domain} already linked` });
        return;
      }
      const undoPayload = res.undo;
      onLinked({
        label: undoPayload.addedDomain ? `${person.name} & @${domain} linked` : `${person.name} linked`,
        undo: async () => {
          const undoRes = await call("org.undoCompanyLink", undoPayload);
          return undoRes.changed !== false;
        },
      });
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  const pickPerson = (p: PersonSummary) => {
    if (!p.email) return;
    const dom = emailDomain(p.email);
    if (dom && !isGenericDomain(dom) && !ownSet.has(dom) && !companyDomains.has(dom)) {
      const impact = domainImpact(dom);
      setStep2({ person: p, domain: dom, ...impact });
      setScopeChoice("only");
      setError(null);
      return;
    }
    void commitPersonOnly(p.email, p.name);
  };

  return (
    <Popover.Root
      open={open}
      onOpenChange={(next) => {
        setOpen(next);
        if (!next) reset();
      }}
    >
      <Popover.Trigger render={trigger as React.ReactElement} />
      <Popover.Portal>
        <Popover.Positioner side="bottom" align="end" sideOffset={6} collisionPadding={8}>
          <Popover.Popup className="menu pop-link">
            {step2 ? (
              <form
                onSubmit={(e) => {
                  e.preventDefault();
                  if (scopeChoice === "domain") {
                    void commitDomainAlias(step2.person, step2.domain);
                  } else if (step2.person.email) {
                    void commitPersonOnly(step2.person.email, step2.person.name);
                  }
                }}
              >
                <div className="menu-label">Link to {company.name}</div>
                <button
                  type="button"
                  className="mi"
                  aria-pressed={scopeChoice === "only"}
                  onClick={() => setScopeChoice("only")}
                >
                  <span className="mi-check" aria-hidden="true">{scopeChoice === "only" && <Icons.check />}</span>
                  <span>Only {step2.person.name}</span>
                </button>
                <button
                  type="button"
                  className="mi"
                  aria-pressed={scopeChoice === "domain"}
                  onClick={() => setScopeChoice("domain")}
                >
                  <span className="mi-check" aria-hidden="true">{scopeChoice === "domain" && <Icons.check />}</span>
                  <span>Everyone @{step2.domain}</span>
                  <small>+{step2.peopleCount} · {step2.meetingCount}</small>
                </button>
                {error && <p className="field-err pop-err">{error}</p>}
                <div className="pop-foot">
                  <button type="button" className="btn g sm" onClick={() => setStep2(null)}>Back</button>
                  <button type="submit" className="btn p sm" disabled={busy}>Link</button>
                </div>
              </form>
            ) : (
              <div>
                <div className="pop-search">
                  <Icons.search />
                  <input
                    autoFocus
                    value={query}
                    onChange={(e) => { setQuery(e.target.value); setError(null); }}
                    placeholder="Search people or enter email…"
                    aria-label="Search people or enter email"
                  />
                </div>
                <div className="pop-list">
                  {canFreeLink && (
                    <button
                      type="button"
                      className="mi"
                      disabled={busy}
                      onClick={() => {
                        const dom = emailDomain(trimmedEmail);
                        if (dom && !isGenericDomain(dom) && !ownSet.has(dom) && !companyDomains.has(dom)) {
                          const impact = domainImpact(dom);
                          setStep2({
                            person: { key: trimmedEmail, name: trimmedEmail.split("@")[0] ?? trimmedEmail, email: trimmedEmail, domain: dom, count: 0, lastAt: "" },
                            domain: dom,
                            ...impact,
                          });
                          setScopeChoice("only");
                          setError(null);
                          return;
                        }
                        void commitPersonOnly(trimmedEmail, trimmedEmail);
                      }}
                    >
                      <Icons.plus />
                      <span>Link “{trimmedEmail}”</span>
                    </button>
                  )}
                  {candidates.length === 0 && !canFreeLink && (
                    <div className="menu-empty">
                      {alreadyInCompany && (exactPerson || exactMember)
                        ? `${(exactPerson ?? exactMember)!.name} is already linked to ${company.name}.`
                        : "No matching people. Type a full email to link."}
                    </div>
                  )}
                  {candidates.map((p) => (
                    <button
                      key={p.key}
                      type="button"
                      className="mi"
                      disabled={busy}
                      onClick={() => pickPerson(p)}
                    >
                      <PersonFace className="face nav-face" name={p.name} email={p.email} aliasEmails={p.emails} seed={p.key} letters={2} />
                      <span className="pop-n">{p.name}</span>
                      {p.domain && <small>{p.domain}</small>}
                    </button>
                  ))}
                </div>
                {error && <p className="field-err pop-err">{error}</p>}
              </div>
            )}
          </Popover.Popup>
        </Popover.Positioner>
      </Popover.Portal>
    </Popover.Root>
  );
}

/** Popover for changing or clearing a person's company from the Person subline. */
export function CompanyPickerPopover({
  person,
  companies,
  trigger,
  onChanged,
}: {
  person: PersonSummary;
  companies: CompanySummary[];
  trigger: ReactNode;
  onChanged?: () => void;
}) {
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const email = person.email;
  if (!email) return null;

  const filtered = companies.filter(
    (c) => !query.trim() || `${c.name} ${c.domain}`.toLowerCase().includes(query.trim().toLowerCase())
  );

  const pick = async (companyId: string | null, companyName?: string) => {
    setBusy(true);
    setError(null);
    try {
      await call("org.setPersonCompany", { email, companyId, companyName });
      setOpen(false);
      setQuery("");
      onChanged?.();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <Popover.Root open={open} onOpenChange={(next) => { setOpen(next); if (!next) { setQuery(""); setError(null); } }}>
      <Popover.Trigger render={trigger as React.ReactElement} />
      <Popover.Portal>
        <Popover.Positioner side="bottom" align="start" sideOffset={6} collisionPadding={8}>
          <Popover.Popup className="menu pop-link">
            <div className="pop-search">
              <Icons.search />
              <input
                autoFocus
                value={query}
                onChange={(e) => { setQuery(e.target.value); setError(null); }}
                placeholder="Choose or create company…"
                aria-label="Choose or create company"
              />
            </div>
            <div className="pop-list">
              {filtered.map((c) => {
                const cid = c.id || `co_dom_${c.domain}`;
                const active = person.companyId === cid;
                return (
                  <button key={cid} type="button" className="mi" disabled={busy} onClick={() => void pick(cid, c.name)}>
                    <span className="mi-check" aria-hidden="true">{active && <Icons.check />}</span>
                    {c.domain ? <CompanyMark domain={c.domain} name={c.name} /> : <span className="nav-co letter">{c.name.slice(0, 1).toUpperCase()}</span>}
                    <span className="pop-n">{c.name}</span>
                    {c.domain && <small>{c.domain}</small>}
                  </button>
                );
              })}
              {query.trim() && !filtered.some((c) => c.name.toLowerCase() === query.trim().toLowerCase()) && (
                <button
                  type="button"
                  className="mi"
                  disabled={busy}
                  onClick={() => void pick(`co_${Date.now()}`, query.trim())}
                >
                  <Icons.plus />
                  <span>New company “{query.trim()}”</span>
                </button>
              )}
              {person.companyId && (
                <>
                  <div className="msep" />
                  <button type="button" className="mi" disabled={busy} onClick={() => void pick(null)}>
                    <span className="mi-check" aria-hidden="true" />
                    <span>No company</span>
                  </button>
                </>
              )}
            </div>
            {error && <p className="field-err pop-err">{error}</p>}
          </Popover.Popup>
        </Popover.Positioner>
      </Popover.Portal>
    </Popover.Root>
  );
}

/** Popover for "+ Add domain" in the Company header. Validates against `@`,
 *  generic domains, and collisions with another company (offering Merge). */
export function AddDomainPopover({
  company,
  companies,
  items,
  trigger,
  onAdded,
  open: controlledOpen,
  onOpenChange: controlledOnOpenChange,
}: {
  company: CompanySummary;
  companies: CompanySummary[];
  items: FeedItem[];
  trigger: ReactNode;
  onAdded: (label: string) => void;
  open?: boolean;
  onOpenChange?: (open: boolean) => void;
}) {
  const companyId = company.id || `co_dom_${company.domain}`;
  const [internalOpen, setInternalOpen] = useState(false);
  const open = controlledOpen !== undefined ? controlledOpen : internalOpen;
  const setOpen = (next: boolean) => {
    controlledOnOpenChange?.(next);
    if (controlledOpen === undefined) setInternalOpen(next);
  };
  const [draft, setDraft] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const normalized = normalizeDomainInput(draft);
  const conflict = useMemo(() => {
    if (!normalized) return null;
    return companies.find((c) => {
      const cid = c.id || `co_dom_${c.domain}`;
      if (cid === companyId) return false;
      const doms = c.domains?.length ? c.domains : [c.domain];
      return doms.some((d) => d.toLowerCase() === normalized);
    }) ?? null;
  }, [companies, companyId, normalized]);

  const preview = useMemo(() => {
    if (!normalized || isGenericDomain(normalized) || conflict) return null;
    const peopleSet = new Set<string>();
    const meetingSet = new Set<string>();
    for (const it of items) {
      if (it.kind !== "meeting") continue;
      for (const p of it.people ?? []) {
        if (emailDomain(p.email) === normalized && p.email) {
          peopleSet.add(p.email.toLowerCase());
          meetingSet.add(it.id);
        }
      }
    }
    return { people: peopleSet.size, meetings: meetingSet.size };
  }, [normalized, conflict, items]);

  const validationError = draft.trim()
    ? draft.includes("@")
      ? "Enter just the domain (like lasttool.com), without @."
      : !normalized
        ? "Enter a valid domain like lasttool.com."
        : isGenericDomain(normalized)
          ? "Personal mail domains can’t be added to a company."
          : null
    : null;

  const submit = async () => {
    if (!normalized || validationError || conflict) return;
    setBusy(true);
    setError(null);
    try {
      const res = await call("org.addCompanyDomain", { companyId, domain: normalized });
      setOpen(false);
      setDraft("");
      onAdded(res.changed === false ? `${company.name} already owns ${normalized}` : `Added ${normalized}`);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <Popover.Root open={open} onOpenChange={(next) => { setOpen(next); if (!next) { setDraft(""); setError(null); } }}>
      <Popover.Trigger render={trigger as React.ReactElement} />
      <Popover.Portal>
        <Popover.Positioner side="bottom" align="start" sideOffset={6} collisionPadding={8}>
          <Popover.Popup className="menu pop-domain">
            <form onSubmit={(e) => { e.preventDefault(); void submit(); }}>
              <label className="field">
                <span className="field-l">Add company domain</span>
                <input
                  autoFocus
                  className="mono"
                  value={draft}
                  onChange={(e) => { setDraft(e.target.value); setError(null); }}
                  placeholder="lasttool.com"
                />
              </label>
              {preview && preview.meetings > 0 && (
                <p className="pop-preview">
                  Adds {preview.people} {preview.people === 1 ? "person" : "people"} and {preview.meetings} {preview.meetings === 1 ? "meeting" : "meetings"}.
                </p>
              )}
              {(validationError || error) && <p className="field-err">{error ?? validationError}</p>}
              {conflict && (
                <div className="pop-conflict">
                  <p className="field-err">Already belongs to {conflict.name}.</p>
                  <button
                    type="button"
                    className="btn s sm"
                    disabled={busy}
                    onClick={async () => {
                      const fromId = conflict.id || `co_dom_${conflict.domain}`;
                      setBusy(true);
                      setError(null);
                      try {
                        await call("org.mergeCompanies", { fromId, intoId: companyId });
                        setOpen(false);
                        setDraft("");
                        onAdded(`Merged ${conflict.name}`);
                      } catch (e) {
                        setError(e instanceof Error ? e.message : String(e));
                      } finally {
                        setBusy(false);
                      }
                    }}
                  >
                    Merge {conflict.name} into {company.name}
                  </button>
                </div>
              )}
              <div className="pop-foot">
                <button type="button" className="btn g sm" onClick={() => setOpen(false)}>Cancel</button>
                <button type="submit" className="btn p sm" disabled={busy || !normalized || !!validationError || !!conflict}>
                  Add
                </button>
              </div>
            </form>
          </Popover.Popup>
        </Popover.Positioner>
      </Popover.Portal>
    </Popover.Root>
  );
}
