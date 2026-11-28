import { useEffect, useRef, useState } from "react";
import { Dialog } from "@base-ui/react/dialog";
import { call, onPush, type ImportProgress, type ImportSource } from "../bridge";
import { Icons } from "./Icons";
import logoAquaVoice from "../logos/import/aquavoice.png";
import logoFireflies from "../logos/import/fireflies.png";
import logoGranola from "../logos/import/granola.png";
import logoWisprFlow from "../logos/import/wisprflow.png";
import logoZoom from "../logos/import/zoom.png";

// Import from…: bring history over from other dictation and meeting apps.
// One row per app: what it brings and one action. Fireflies asks for the
// user's own API key inline; nothing is stored.

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");
const n = (x: number) => x.toLocaleString();
/** Each source's official app icon or mark, bundled so web-only apps (Fireflies, Aqua Voice) have one too. */
const LOGO: Record<ImportSource["id"], string> = {
  zoomLocal: logoZoom, wisprFlow: logoWisprFlow, aquaVoice: logoAquaVoice, fireflies: logoFireflies, granola: logoGranola,
};
const KEY_HELP: Record<string, string> = {
  fireflies: "In Fireflies, open Settings › Developer settings. The key isn’t saved.",
  aquaVoice: "At app.aquavoice.com/api-dashboard, create a key with read access. The key isn’t saved.",
  granola: "In Granola, open Settings › Connectors › API keys (Business and Enterprise plans). The key isn’t saved.",
};

function Row({ s, onDone }: { s: ImportSource; onDone: () => void }) {
  const [busy, setBusy] = useState(false);
  const [askKey, setAskKey] = useState(false);
  const [key, setKey] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [result, setResult] = useState<string | null>(null);
  const noun = s.kind === "meetings" ? "meetings" : "dictations";
  const [progress, setProgress] = useState<ImportProgress | null>(null);
  useEffect(() => onPush((e) => { if (e.name === "import.progress" && e.payload.source === s.id) setProgress(e.payload); }), [s.id]);
  const progressText = (p: ImportProgress) => {
    const of = p.total != null ? ` ${n(p.done)} of ${n(p.total)}` : p.done ? ` · ${n(p.done)} found` : "";
    return { reading: "Reading…", listing: `Finding ${noun}…${p.done ? ` ${n(p.done)} so far` : ""}`, fetching: `Downloading${of}`, transcribing: `Transcribing${of}`, saving: `Saving${of}` }[p.phase] ?? `Importing${of}`;
  };

  const run = async () => {
    if (s.needsKey && !askKey) { setAskKey(true); return; }
    setBusy(true); setError(null); setResult(null); setProgress(null);
    try {
      const r = await call("import.run", { source: s.id, apiKey: s.needsKey ? key : undefined });
      setResult(r.imported === 0 && r.skipped > 0 ? `Already up to date · ${n(r.skipped)} ${noun}`
        : `Imported ${n(r.imported)} ${noun}${r.skipped ? ` · ${n(r.skipped)} already here` : ""}`);
      setAskKey(false); setKey("");
      onDone();
    } catch (e) { setError(errorText(e)); }
    finally { setBusy(false); setProgress(null); }
  };

  // A source we don't ship a logo for yet falls back to the kind's own icon, as feed rows do.
  const KindIcon = s.kind === "meetings" ? Icons.meeting : Icons.dictation;
  const logo = LOGO[s.id];
  return (
    <li className="imp-row">
      <span className="imp-logo" aria-hidden="true">
        {logo ? <img src={logo} width={24} height={24} alt="" draggable={false} /> : <KindIcon />}
      </span>
      <span className="imp-w">
        <b>{s.name}</b>
        <small aria-live="polite">{busy ? (progress ? progressText(progress) : "Starting…") : result ?? s.detail}</small>
        {busy && (
          <span className="imp-bar" role="progressbar" aria-label={`Importing from ${s.name}`}
            aria-valuemin={0} aria-valuemax={progress?.total ?? undefined} aria-valuenow={progress?.total != null ? progress.done : undefined}>
            <i style={progress?.total ? { width: `${Math.max(2, (progress.done / Math.max(1, progress.total)) * 100)}%` } : undefined} className={progress?.total ? "" : "indeterminate"} />
          </span>
        )}
      </span>
      {askKey && !busy
        ? <button className="btn g sm" onClick={() => { setAskKey(false); setKey(""); setError(null); }}>Cancel</button>
        : <button className="btn s sm" onClick={run} disabled={busy}>{busy ? "Importing…" : result ? "Import again" : "Import"}</button>}
      {askKey && !busy && (
        <form className="imp-key" noValidate onSubmit={(e) => { e.preventDefault(); if (key.trim()) run(); else setError("Paste your Fireflies API key."); }}>
          <span className="imp-key-row">
            <label className="field">
              <span className="field-l">API key</span>
              <input type="password" autoFocus autoComplete="off" spellCheck={false} value={key}
                onChange={(e) => { setKey(e.target.value); setError(null); }}
                aria-invalid={!!error} aria-describedby={`imp-help-${s.id}${error ? ` imp-err-${s.id}` : ""}`} />
            </label>
            <button className="btn p" type="submit" disabled={busy}>{busy ? "Importing…" : "Import"}</button>
          </span>
          <p className="imp-help" id={`imp-help-${s.id}`}>{KEY_HELP[s.id] ?? "The key isn’t saved."}</p>
          {error && <p className="field-err" id={`imp-err-${s.id}`} role="alert">{error}</p>}
        </form>
      )}
      {error && !askKey && <p className="field-err imp-err" role="alert">{error}</p>}
    </li>
  );
}

export function ImportDialog({ open, onOpenChange, onImported }: { open: boolean; onOpenChange: (o: boolean) => void; onImported: () => void }) {
  const [sources, setSources] = useState<ImportSource[] | null>(null);
  const popupRef = useRef<HTMLDivElement>(null);
  useEffect(() => { if (open) call("import.sources").then(setSources); }, [open]);
  return (
    <Dialog.Root open={open} onOpenChange={onOpenChange}>
      <Dialog.Portal>
        <Dialog.Backdrop className="scrim" />
        <Dialog.Popup className="mini-dialog imp" ref={popupRef} initialFocus={(type) => (type === "keyboard" ? true : popupRef.current)}>
          <Dialog.Title className="h2 sm">Import</Dialog.Title>
          <Dialog.Description className="dlg-sub">Bring your history over. Running it again adds only what’s new.</Dialog.Description>
          <ul className="imp-list">
            {(sources ?? []).filter((s) => s.available).map((s) => <Row key={s.id} s={s} onDone={onImported} />)}
          </ul>
          <div className="dlg-a"><Dialog.Close className="btn g">Done</Dialog.Close></div>
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
