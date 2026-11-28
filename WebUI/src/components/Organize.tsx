import { useEffect, useRef, useState } from "react";
import { PersonFace, useDomainIcon } from "./PersonFace";
import { BrandMark, luminance } from "./AppLogo";
import { resolveBrand } from "../brands";
import { companyGlyph } from "../companies";
import { Menu } from "@base-ui/react/menu";
import { Dialog } from "@base-ui/react/dialog";
import { AlertDialog } from "@base-ui/react/alert-dialog";
import { call, type FeedItem, type CompanySummary, type FolderSummary, type PersonSummary, type Suggestion, type TagSummary } from "../bridge";
import type { BrandSource } from "../brands";
import { Icons } from "./Icons";

// Folders, tags and people: the organize layer over meetings, memos and
// dictations. Swift owns the data (OrganizationStore); these call org.*.

export const ITEM_MIME = "application/x-resonant-item";

export async function acceptSuggestion(item: FeedItem, s: Suggestion) {
  if (s.kind === "folder" && s.folderID) await call("org.addToFolder", { itemId: item.id, folderId: s.folderID });
  else await call("org.createFolder", { name: s.name, itemId: item.id });
}

export const initials = (name: string) => name.split(/\s+/).filter(Boolean).slice(0, 2).map((w) => w[0]!.toUpperCase()).join("");

/** Up to three people as overlapping initials; the rest as "+n". */
export function Faces({ people, max = 3 }: { people: { name: string | null; email: string | null }[]; max?: number }) {
  const shown = people.slice(0, max);
  const extra = people.length - shown.length;
  if (!people.length) return null;
  const label = people.map((p) => p.name ?? p.email).join(", ");
  return (
    <span className="faces-sm" role="img" aria-label={label} title={label}>
      {shown.map((p, i) => <PersonFace key={i} name={p.name} email={p.email} />)}
      {extra > 0 && <span className="face more">+{extra}</span>}
    </span>
  );
}

/** "Add Globex?" — the first suggestion as a one-click chip. */
export function SuggestionChip({ item, onDismiss }: { item: FeedItem; onDismiss: () => void }) {
  const s = item.suggestions?.[0];
  const [busy, setBusy] = useState(false);
  if (!s) return null;
  return (
    <span className="sugg" title={s.reason}>
      <button
        className="sugg-add"
        disabled={busy}
        onClick={async (e) => { e.stopPropagation(); setBusy(true); try { await acceptSuggestion(item, s); } finally { setBusy(false); } }}
      >
        <Icons.folder />{s.kind === "newFolder" ? `New folder “${s.name}”` : `Add to ${s.name}`}
      </button>
      <button className="sugg-x" aria-label={`Dismiss suggestion ${s.name}`} onClick={(e) => { e.stopPropagation(); onDismiss(); }}><Icons.x /></button>
    </span>
  );
}

/** Row "…" menu: a meeting's folder (one, like Granola), new folder, tags. */
export function ItemMenu({ item, folders, onNewFolder, onEditTags, onAutoTag }: {
  item: FeedItem; folders: FolderSummary[]; onNewFolder: () => void; onEditTags: () => void;
  /** Meetings only: tag from the notes. Dictations already carry their app. */
  onAutoTag?: () => void;
}) {
  const current = item.folderIds?.[0] ?? "";
  const isMeeting = item.kind === "meeting";
  const suggestion = isMeeting && !current ? item.suggestions?.[0] : undefined;
  return (
    <Menu.Root>
      <Menu.Trigger className="row-act" aria-label="Organize"><Icons.more /></Menu.Trigger>
      <Menu.Portal>
        <Menu.Positioner side="bottom" align="end" sideOffset={4}>
          <Menu.Popup className="menu">
            {isMeeting && (
              <>
                {suggestion && (
                  <>
                    <Menu.Item className="mi" onClick={() => acceptSuggestion(item, suggestion)} title={suggestion.reason}>
                      <Icons.folder />{suggestion.kind === "newFolder" ? `New folder “${suggestion.name}”` : `Add to ${suggestion.name}`}
                      <small>Suggested</small>
                    </Menu.Item>
                    <div className="msep" />
                  </>
                )}
                <Menu.Group>
                  <Menu.GroupLabel className="menu-label">Folder</Menu.GroupLabel>
                  <Menu.RadioGroup value={current} onValueChange={(v: string) => (v ? call("org.addToFolder", { itemId: item.id, folderId: v }) : call("org.removeFromFolder", { itemId: item.id, folderId: current }))}>
                    {folders.map((f) => (
                      <Menu.RadioItem key={f.id} value={f.id} className="mi" closeOnClick>
                        <span className="mi-check" aria-hidden="true">{current === f.id && <Icons.check />}</span>{f.name}
                      </Menu.RadioItem>
                    ))}
                    {current && (
                      <Menu.RadioItem value="" className="mi" closeOnClick>
                        <span className="mi-check" aria-hidden="true" />Remove from folder
                      </Menu.RadioItem>
                    )}
                  </Menu.RadioGroup>
                  <Menu.Item className="mi" onClick={onNewFolder}><Icons.plus />New folder…</Menu.Item>
                </Menu.Group>
                <div className="msep" />
              </>
            )}
            <Menu.Item className="mi" onClick={onEditTags}><Icons.tag />{item.tags?.length ? "Edit tags…" : "Add tags…"}</Menu.Item>
            {isMeeting && onAutoTag && <Menu.Item className="mi" onClick={onAutoTag}><Icons.tag />Auto-tag from notes</Menu.Item>}
            <Menu.Item className="mi" onClick={() => call("item.copy", { id: item.id })}><Icons.copy />Copy text</Menu.Item>
          </Menu.Popup>
        </Menu.Positioner>
      </Menu.Portal>
    </Menu.Root>
  );
}

/** Small dialog: name a folder (new, or rename). Shows the store's error inline. */
export function FolderNameDialog({ open, onOpenChange, title, initial = "", submitLabel, onSubmit }: {
  open: boolean; onOpenChange: (o: boolean) => void; title: string; initial?: string; submitLabel: string;
  onSubmit: (name: string) => Promise<unknown>;
}) {
  const [name, setName] = useState(initial);
  const [error, setError] = useState<string | null>(null);
  useEffect(() => { if (open) { setName(initial); setError(null); } }, [open, initial]);
  const submit = async () => {
    try { await onSubmit(name); onOpenChange(false); }
    catch (e) { setError(e instanceof Error ? e.message : String(e)); }
  };
  return (
    <Dialog.Root open={open} onOpenChange={onOpenChange}>
      <Dialog.Portal>
        <Dialog.Backdrop className="scrim" />
        <Dialog.Popup className="mini-dialog">
          <Dialog.Title className="h2 sm">{title}</Dialog.Title>
          <form onSubmit={(e) => { e.preventDefault(); submit(); }}>
            <label className="field">
              <span className="field-l">Name</span>
              <input autoFocus value={name} onChange={(e) => { setName(e.target.value); setError(null); }} placeholder="Acme, Hiring, 1:1s…"
                aria-invalid={!!error} aria-describedby={error ? "folder-err" : undefined} />
            </label>
            {error && <p className="field-err" id="folder-err">{error}</p>}
            <div className="dlg-a">
              <Dialog.Close className="btn g">Cancel</Dialog.Close>
              <button className="btn p" type="submit">{submitLabel}</button>
            </div>
          </form>
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}

/** Tag editor: chips you can remove, an input that adds on Enter or comma, and existing tags to pick. */
export function TagDialog({ item, allTags, onOpenChange }: { item: FeedItem | null; allTags: TagSummary[]; onOpenChange: (o: boolean) => void }) {
  const [tags, setTags] = useState<string[]>([]);
  const [draft, setDraft] = useState("");
  const input = useRef<HTMLInputElement>(null);
  useEffect(() => { if (item) { setTags(item.tags ?? []); setDraft(""); } }, [item]);
  // One normalisation for Enter, comma and Save: no leading #, single spaces, no case-insensitive duplicates.
  const withTag = (list: string[], raw: string) => {
    const t = raw.replace(/^#+/, "").trim().replace(/\s+/g, " ");
    return t && !list.some((x) => x.toLowerCase() === t.toLowerCase()) ? [...list, t] : list;
  };
  const add = (raw: string) => { setTags(withTag(tags, raw)); setDraft(""); };
  const save = async () => {
    if (!item) return;
    const final = withTag(tags, draft);
    await call("org.setTags", { itemId: item.id, tags: final });
    onOpenChange(false);
  };
  const picks = allTags.map((t) => t.name).filter((t) => !tags.some((x) => x.toLowerCase() === t.toLowerCase()) && t.toLowerCase().includes(draft.trim().toLowerCase().replace(/^#/, ""))).slice(0, 8);
  return (
    <Dialog.Root open={!!item} onOpenChange={onOpenChange}>
      <Dialog.Portal>
        <Dialog.Backdrop className="scrim" />
        <Dialog.Popup className="mini-dialog">
          <Dialog.Title className="h2 sm">Tags</Dialog.Title>
          <p className="dlg-sub">{item?.kind === "dictation" ? item.text : item?.title || item?.text}</p>
          <div className="tag-box" onClick={() => input.current?.focus()}>
            {tags.map((t) => (
              <span key={t} className="tag-chip">#{t}<button aria-label={`Remove tag ${t}`} onClick={() => setTags(tags.filter((x) => x !== t))}><Icons.x /></button></span>
            ))}
            <input ref={input} autoFocus value={draft} placeholder={tags.length ? "" : "hiring, q4, design…"} aria-label="Add a tag"
              onChange={(e) => { const v = e.target.value; if (v.endsWith(",")) add(v.slice(0, -1)); else setDraft(v); }}
              onKeyDown={(e) => {
                if (e.key === "Enter") { e.preventDefault(); draft.trim() ? add(draft) : save(); }
                if (e.key === "Backspace" && !draft && tags.length) setTags(tags.slice(0, -1));
              }} />
          </div>
          {picks.length > 0 && (
            <div className="tag-picks">
              {picks.map((t) => <button key={t} className="tag-chip ghost" onClick={() => add(t)}>#{t}</button>)}
            </div>
          )}
          <div className="dlg-a">
            <Dialog.Close className="btn g">Cancel</Dialog.Close>
            <button className="btn p" onClick={save}>Save</button>
          </div>
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}

export interface AppSummary {
  key: string;
  name: string;
  count: number;
  source: BrandSource;
}

export type Scope =
  | { type: "all" }
  | { type: "folder"; id: string }
  | { type: "app"; key: string }
  | { type: "person"; key: string }
  | { type: "company"; domain: string }
  | { type: "tag"; name: string };

/** A company's logo on a small rounded tile: a brand we know (its app logo or
 * official glyph), else the icon from the company's own website, else its first
 * letter. See companies.ts for the order. */
export function CompanyMark({ domain, name, className = "nav-co", size = 16 }: { domain: string; name: string; className?: string; size?: number }) {
  const source = { url: `https://${domain}` };
  const brand = resolveBrand(source);
  const glyph = brand ? undefined : companyGlyph(domain);
  const site = useDomainIcon(brand || glyph ? null : `team@${domain}`);
  const inner = Math.round(size * 0.75);
  if (brand) {
    return <span className={className + " tile"} title={name}><BrandMark source={source} size={inner} fallback={name.slice(0, 1).toUpperCase()} /></span>;
  }
  if (glyph) {
    const hex = `#${glyph.hex}`;
    const lum = luminance(hex);
    // Near-black or near-white brand colours (Vercel, GitHub, Notion…) follow the text colour.
    const fill = lum < 60 || lum > 235 ? "var(--ink)" : hex;
    return (
      <span className={className + " tile"} title={name}>
        <svg role="img" aria-label={name} viewBox="0 0 24 24" width={inner} height={inner} fill={fill}><path d={glyph.path} /></svg>
      </span>
    );
  }
  return site
    ? <img className={className} src={site} alt="" title={name} draggable={false} />
    : <span className={className + " letter"} aria-hidden="true">{name.slice(0, 1).toUpperCase()}</span>;
}

const TAGS_SHOWN = 8;

/** Sidebar: folders (drop targets, rename/delete), people, tags. Apps you talk
 * into live in Insights, not here. */
export function SidebarLibrary({ folders, companies = [], people, tags, scope, setScope, onNewFolder, onRename, onDelete, active = true }: {
  folders: FolderSummary[]; companies?: CompanySummary[]; people: PersonSummary[]; tags: TagSummary[];
  scope: Scope; setScope: (s: Scope) => void;
  onNewFolder: () => void; onRename: (f: FolderSummary) => void; onDelete: (f: FolderSummary) => void;
  active?: boolean;
}) {
  const [dropTarget, setDropTarget] = useState<string | null>(null);
  const [allTags, setAllTags] = useState(false);
  const shownTags = allTags ? tags : tags.slice(0, TAGS_SHOWN);
  return (
    <>
      <div className="nav-h eyebrow nav-h-row">
        <span>Folders</span>
        <button className="nav-add" onClick={onNewFolder} aria-label="New folder"><Icons.plus /></button>
      </div>
      <nav className="nav" aria-label="Folders">
        {folders.length === 0 && <button className="nav-hint" onClick={onNewFolder}>Create a folder for your meetings</button>}
        {folders.map((f) => (
          <div key={f.id} className={"nav-folder" + (dropTarget === f.id ? " drop" : "")}
            onDragOver={(e) => { if (e.dataTransfer.types.includes(ITEM_MIME)) { e.preventDefault(); e.dataTransfer.dropEffect = "move"; setDropTarget(f.id); } }}
            onDragLeave={() => setDropTarget((d) => (d === f.id ? null : d))}
            onDrop={(e) => { e.preventDefault(); setDropTarget(null); const id = e.dataTransfer.getData(ITEM_MIME); if (id) call("org.addToFolder", { itemId: id, folderId: f.id }); }}>
            <button aria-current={active && scope.type === "folder" && scope.id === f.id ? "page" : undefined} onClick={() => setScope({ type: "folder", id: f.id })}>
              <Icons.folder /><span className="nav-l" title={f.name}>{f.name}</span><span className="c">{f.count}</span>
            </button>
            <Menu.Root>
              <Menu.Trigger className="nav-more" aria-label={`Folder options for ${f.name}`}><Icons.more /></Menu.Trigger>
              <Menu.Portal>
                <Menu.Positioner side="right" align="start" sideOffset={4}>
                  <Menu.Popup className="menu">
                    <Menu.Item className="mi" onClick={() => onRename(f)}>Rename…</Menu.Item>
                    {!f.builtIn && <Menu.Item className="mi danger" onClick={() => onDelete(f)}>Delete folder</Menu.Item>}
                  </Menu.Popup>
                </Menu.Positioner>
              </Menu.Portal>
            </Menu.Root>
          </div>
        ))}
      </nav>
      {companies.length > 0 && (
        <>
          <div className="nav-h eyebrow">Companies</div>
          <nav className="nav">
            {companies.map((c) => (
              <button key={c.domain} title={`${c.domain} · ${c.people === 1 ? "1 person" : `${c.people} people`}`}
                aria-current={active && scope.type === "company" && scope.domain === c.domain ? "page" : undefined}
                onClick={() => setScope({ type: "company", domain: c.domain })}>
                <CompanyMark domain={c.domain} name={c.name} /><span className="nav-l">{c.name}</span><span className="c">{c.count}</span>
              </button>
            ))}
          </nav>
        </>
      )}
      {people.length > 0 && (
        <>
          <div className="nav-h eyebrow">People</div>
          <nav className="nav" aria-label="People">
            {people.map((p) => (
              <button key={p.key} title={p.email ?? undefined} aria-current={active && scope.type === "person" && scope.key === p.key ? "page" : undefined} onClick={() => setScope({ type: "person", key: p.key })}>
                <PersonFace className="face nav-face" name={p.name} email={p.email} letters={2} /><span className="nav-l">{p.name}</span><span className="c">{p.count}</span>
              </button>
            ))}
          </nav>
        </>
      )}
      {tags.length > 0 && (
        <>
          <div className="nav-h eyebrow">Tags</div>
          <nav className="nav" aria-label="Tags">
            {shownTags.map((t) => (
              <button key={t.name} aria-current={active && scope.type === "tag" && scope.name === t.name ? "page" : undefined} onClick={() => setScope({ type: "tag", name: t.name })}>
                <span className="nav-hash" aria-hidden="true">#</span><span className="nav-l" title={t.name}>{t.name}</span><span className="c">{t.count}</span>
              </button>
            ))}
            {tags.length > TAGS_SHOWN && (
              <button className="nav-more-link" aria-expanded={allTags} onClick={() => setAllTags(!allTags)}>
                {allTags ? "Show fewer" : `Show all ${tags.length}`}
              </button>
            )}
          </nav>
        </>
      )}
    </>
  );
}

/** Deleting a folder never deletes what's in it; the dialog says so. */
export function DeleteFolderDialog({ folder, onOpenChange }: { folder: FolderSummary | null; onOpenChange: (o: boolean) => void }) {
  return (
    <AlertDialog.Root open={!!folder} onOpenChange={onOpenChange}>
      <AlertDialog.Portal>
        <AlertDialog.Backdrop className="scrim" />
        <AlertDialog.Popup className="mini-dialog">
          <AlertDialog.Title className="h2 sm">Delete “{folder?.name}”?</AlertDialog.Title>
          <AlertDialog.Description className="dlg-sub">
            The folder goes away. {folder?.count === 1 ? "Its 1 meeting stays" : `Its ${folder?.count ?? 0} meetings stay`} in Home, with their tags.
          </AlertDialog.Description>
          <div className="dlg-a">
            <AlertDialog.Close className="btn g">Cancel</AlertDialog.Close>
            <button className="btn danger" onClick={async () => { if (folder) await call("org.deleteFolder", { folderId: folder.id }); onOpenChange(false); }}>Delete folder</button>
          </div>
        </AlertDialog.Popup>
      </AlertDialog.Portal>
    </AlertDialog.Root>
  );
}

/** Confirmation before permanently deleting a meeting. */
export function DeleteItemDialog({ item, onOpenChange, onDeleted }: { item: FeedItem | null; onOpenChange: (o: boolean) => void; onDeleted?: () => void }) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  useEffect(() => { setError(null); }, [item?.id]);
  const kind = item?.kind ?? "meeting";
  const noun = kind === "dictation" ? "dictation" : kind === "memo" ? "memo" : "meeting";
  const raw = item?.title || item?.text || `this ${noun}`;
  // Dictations have no title: quote their opening words, not the whole paragraph.
  const label = raw.length > 60 ? `${raw.slice(0, 57).trimEnd()}…` : raw;
  const lost = kind === "dictation" ? "this dictation" : kind === "memo" ? "this memo, its audio and its transcript" : "this meeting, its transcript, and its notes";
  return (
    <AlertDialog.Root open={!!item} onOpenChange={onOpenChange}>
      <AlertDialog.Portal>
        <AlertDialog.Backdrop className="scrim" />
        <AlertDialog.Popup className="mini-dialog">
          <AlertDialog.Title className="h2 sm">Delete “{label}”?</AlertDialog.Title>
          <AlertDialog.Description className="dlg-sub">
            This permanently deletes {lost} from Resonant. You can’t undo this.
          </AlertDialog.Description>
          {error && <p className="field-err" role="alert">{error}</p>}
          <div className="dlg-a">
            <AlertDialog.Close className="btn g" disabled={busy}>Cancel</AlertDialog.Close>
            <button
              className="btn danger"
              disabled={busy}
              onClick={async () => {
                if (!item) return;
                setBusy(true);
                setError(null);
                try {
                  const res = await call("item.delete", { id: item.id });
                  if (!res?.ok) {
                    setError(`Can’t delete this ${noun} while it is recording or finishing. Try again when it’s saved.`);
                    return;
                  }
                  onDeleted?.();
                  onOpenChange(false);
                } catch (e) {
                  setError(e instanceof Error ? e.message : `Couldn’t delete this ${noun}. Try again.`);
                } finally {
                  setBusy(false);
                }
              }}
            >
              Delete {noun}
            </button>
          </div>
        </AlertDialog.Popup>
      </AlertDialog.Portal>
    </AlertDialog.Root>
  );
}
