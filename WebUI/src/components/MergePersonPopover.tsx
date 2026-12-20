import { useId, useMemo, useState, type ReactElement } from "react";
import { Popover } from "@base-ui/react/popover";
import type { MergePeopleResult, PersonSummary } from "../bridge";
import { isWindowsPlatform } from "../platform";
import { mergePeopleWithUndo, personIdentityKeys, plural } from "../personIdentity";
import { Icons } from "./Icons";
import { PersonFace } from "./PersonFace";
import "./person-merge.css";

function nameTokens(name: string): Set<string> {
  return new Set(name.toLowerCase().split(/[^\p{L}\p{N}]+/u).filter((t) => t.length > 1));
}

function sharesName(a: string, b: Set<string>): boolean {
  for (const t of nameTokens(a)) if (b.has(t)) return true;
  return false;
}

/** Manual merge: pick one or more other people, choose whose name and email
 *  to keep, then merge. Posts the shared Undo notice and calls `onMerged`. */
export function MergePersonPopover({
  person,
  allPeople,
  trigger,
  onMerged,
}: {
  person: PersonSummary;
  allPeople: PersonSummary[];
  trigger: ReactElement;
  onMerged?: (summary: { result: MergePeopleResult; label: string }) => void;
}) {
  const radioName = useId();
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState("");
  const [picked, setPicked] = useState<string[]>([]);
  const [primaryKey, setPrimaryKey] = useState(person.key);
  const [step, setStep] = useState<"pick" | "review">("pick");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const reset = () => {
    setQuery("");
    setPicked([]);
    setPrimaryKey(person.key);
    setStep("pick");
    setError(null);
  };

  const ownKeys = useMemo(() => personIdentityKeys(person), [person]);
  const ownTokens = useMemo(() => nameTokens(person.name), [person.name]);
  const candidates = useMemo(() => {
    const q = query.trim().toLowerCase();
    return allPeople
      .filter((p) => !p.isSelf && !ownKeys.has(p.key.toLowerCase()))
      .filter((p) => !q || [p.name, ...personIdentityKeys(p)].join(" ").toLowerCase().includes(q))
      .map((p) => ({ p, similar: sharesName(p.name, ownTokens) }))
      .sort((a, b) => Number(b.similar) - Number(a.similar) || b.p.count - a.p.count || a.p.name.localeCompare(b.p.name))
      .slice(0, 40);
  }, [allPeople, ownKeys, ownTokens, query]);

  const pickedPeople = useMemo(
    () => picked.map((k) => allPeople.find((p) => p.key === k)).filter((p): p is PersonSummary => p !== undefined),
    [picked, allPeople],
  );
  const group = [person, ...pickedPeople];
  const primary = group.find((p) => p.key === primaryKey) ?? person;
  const identityCount = new Set(group.flatMap((p) => [...personIdentityKeys(p)].filter((k) => k.includes("@")))).size;

  const togglePick = (key: string) => {
    setError(null);
    const removing = picked.includes(key);
    setPicked((prev) => (prev.includes(key) ? prev.filter((k) => k !== key) : [...prev, key]));
    if (removing && key === primaryKey) setPrimaryKey(person.key);
  };

  const submit = async () => {
    if (pickedPeople.length === 0 || busy) return;
    setBusy(true);
    setError(null);
    const sourceKeys = group.filter((p) => p.key !== primary.key).map((p) => p.key);
    const label = `Merged ${plural(group.length, "profile")} into ${primary.name}`;
    try {
      const chosenDisplayName = primary.name.trim();
      const result = await mergePeopleWithUndo(
        {
          primaryKey: primary.key,
          sourceKeys,
          ...(chosenDisplayName ? { displayName: chosenDisplayName } : {}),
        },
        label,
        { surface: "person", origin: "inline", personKey: person.key },
      );
      setOpen(false);
      reset();
      onMerged?.({ result, label });
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <Popover.Root
      open={open}
      onOpenChange={(next) => {
        setOpen(next);
        if (!next) reset();
      }}
    >
      <Popover.Trigger render={trigger} />
      <Popover.Portal>
        <Popover.Positioner side="bottom" align="start" sideOffset={6} collisionPadding={8}>
          <Popover.Popup className="menu pop-link pop-merge">
            {step === "pick" ? (
              <div>
                <div className="menu-label">Merge with {person.name}</div>
                <div className="pop-search">
                  <Icons.search />
                  <input
                    autoFocus
                    value={query}
                    onChange={(e) => setQuery(e.target.value)}
                    placeholder="Search people…"
                    aria-label="Search people to merge"
                  />
                </div>
                <div className="pop-list" role="group" aria-label="People">
                  {candidates.length === 0 && <div className="menu-empty">No other people match.</div>}
                  {candidates.map(({ p, similar }) => {
                    const on = picked.includes(p.key);
                    return (
                      <button key={p.key} type="button" className="mi" aria-pressed={on} onClick={() => togglePick(p.key)}>
                        <span className={"pmc-box sm" + (on ? " on" : "")} aria-hidden="true">{on && <Icons.check />}</span>
                        <PersonFace className="face nav-face" name={p.name} email={p.email} aliasEmails={p.emails} seed={p.key} letters={2} />
                        <span className="pop-n">
                          <span className="pop-merge-n">{p.name}</span>
                          {p.email && <span className="pop-merge-e">{p.email}</span>}
                        </span>
                        {similar && <small>Similar name</small>}
                      </button>
                    );
                  })}
                </div>
                <div className="pop-foot pop-merge-foot">
                  <span className="pop-merge-count">{picked.length ? `${picked.length} selected` : "Select people"}</span>
                  <button type="button" className="btn g sm" onClick={() => setOpen(false)}>Cancel</button>
                  <button type="button" className="btn p sm" disabled={picked.length === 0} onClick={() => setStep("review")}>Continue</button>
                </div>
              </div>
            ) : (
              <form onSubmit={(e) => { e.preventDefault(); void submit(); }}>
                <div className="menu-label">Keep whose name and email?</div>
                <div className="pop-list" role="radiogroup" aria-label="Primary profile">
                  {group.map((p) => {
                    const on = p.key === primary.key;
                    return (
                      <label key={p.key} className={"mi" + (on ? " on" : "")}>
                        <input type="radio" autoFocus={on && isWindowsPlatform()} name={radioName} checked={on} disabled={busy} onChange={() => setPrimaryKey(p.key)} />
                        <span className="mi-check" aria-hidden="true">{on && <Icons.check />}</span>
                        <PersonFace className="face nav-face" name={p.name} email={p.email} aliasEmails={p.emails} seed={p.key} letters={2} />
                        <span className="pop-n">
                          <span className="pop-merge-n">{p.name}</span>
                          {p.email && <span className="pop-merge-e">{p.email}</span>}
                        </span>
                        {p.key === person.key && <small>Current</small>}
                      </label>
                    );
                  })}
                </div>
                <p className="pop-preview">
                  Combines {plural(group.length, "profile")}
                  {identityCount > 1 ? ` and ${plural(identityCount, "email")}` : ""} into {primary.name}. You can undo this.
                </p>
                {error && <p className="field-err pop-err" role="alert">{error}</p>}
                <div className="pop-foot">
                  <button type="button" className="btn g sm" disabled={busy} onClick={() => setStep("pick")}>Back</button>
                  <button type="submit" className="btn p sm" disabled={busy}>
                    {busy ? "Merging…" : `Merge ${plural(group.length, "profile")}`}
                  </button>
                </div>
              </form>
            )}
          </Popover.Popup>
        </Popover.Positioner>
      </Popover.Portal>
    </Popover.Root>
  );
}
