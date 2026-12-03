import { useEffect, useId, useRef, useState, type ReactNode } from "react";
import { call } from "../bridge";
import { useHotkeyInfo } from "../hotkeys";
import { useWelcome, type WelcomeCardId } from "../welcome";
import { Icons } from "./Icons";
import { Keys } from "./Keys";
import { Mark } from "./Mark";
import "./welcome.css";
import { isWindowsPlatform, revealLabel, thisDevice } from "../platform";

// First-visit cards: one per section, inline above the content, never a modal.
// Closing one is remembered (welcome.ts), so each shows until you close it.

const EXIT_MS = 160;
const FOCUSABLE = "button:not(:disabled), [href], input, select, textarea, [tabindex]:not([tabindex='-1'])";

function prefersReducedMotion(): boolean {
  return typeof matchMedia === "function" && matchMedia("(prefers-reduced-motion: reduce)").matches;
}

/** The card shell: eyebrow, title, body, and a close button that remembers. */
function WelcomeCard({ id, label, eyebrow, title, compact, className, children }: {
  id: WelcomeCardId; label: string; eyebrow: ReactNode; title: string; compact?: boolean; className?: string; children: ReactNode;
}) {
  const { open, dismiss } = useWelcome(id);
  const [leaving, setLeaving] = useState(false);
  const timer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const titleId = useId();
  const ref = useRef<HTMLElement>(null);
  const dismissRef = useRef(dismiss);
  dismissRef.current = dismiss;
  // Unmounted mid-exit (e.g. navigating away): still remember the close.
  useEffect(() => () => {
    if (timer.current) { clearTimeout(timer.current); timer.current = null; dismissRef.current(); }
  }, []);
  if (!open) return null;
  // Keyboard focus would fall to <body> with the card gone: hand it to the next control.
  const done = () => {
    const card = ref.current;
    if (card?.contains(document.activeElement)) {
      let next = card.nextElementSibling;
      while (next && !next.matches(FOCUSABLE) && !next.querySelector(FOCUSABLE)) next = next.nextElementSibling;
      const target = next?.matches(FOCUSABLE) ? next : next?.querySelector(FOCUSABLE);
      if (target instanceof HTMLElement) target.focus();
    }
    timer.current = null;
    dismiss();
  };
  const close = () => {
    if (leaving) return;
    if (prefersReducedMotion()) { done(); return; }
    setLeaving(true);
    timer.current = setTimeout(done, EXIT_MS);
  };
  return (
    <section ref={ref} className={"welcome" + (compact ? " compact" : "") + (className ? ` ${className}` : "") + (leaving ? " leaving" : "")} aria-labelledby={titleId} data-welcome={id}>
      <div className="welcome-h">
        <span className="eyebrow welcome-eyebrow">{eyebrow}</span>
        <button type="button" className="welcome-x" aria-label={`Close ${label}`} data-tip="Close" onClick={close}>
          <Icons.x />
        </button>
      </div>
      <h2 className="welcome-t" id={titleId}>{title}</h2>
      {children}
    </section>
  );
}

/** Home, on a new vault: what Resonant is, the keys, the sidebar, and where to get help. */
export function HomeWelcome({ onOpenVault, onOpenSupport }: { onOpenVault: () => void; onOpenSupport: () => void }) {
  const hk = useHotkeyInfo();
  // fn, Control and Shift sit together at the bottom-left of a Mac keyboard;
  // a custom trigger may not, so only then do we name the corner.
  // PC keyboards put fn elsewhere (or nowhere), so Windows never names the corner.
  const corner = hk.isFn && !isWindowsPlatform();
  const press = hk.verb === "Tap" ? "Press" : "Hold";
  const lede = corner
    ? "Your dictations, memos and meetings all land here. Start any of them from the bottom-left corner of your keyboard."
    : "Your dictations, memos and meetings all land here. Start any of them from a few keys.";
  return (
    <WelcomeCard id="home" label="welcome" eyebrow={<><Mark size={14} />Welcome to Resonant</>} title="Everything you say, in one place">
      <p className="welcome-p">{lede}</p>
      <ul className="welcome-shortcuts" aria-label="Shortcuts">
        <li><Keys keys={[hk.triggerKey]} /><span>{hk.verb} to dictate into any app</span></li>
        {hk.memoAvailable && <li><Keys keys={hk.memoKeys} /><span>{press} to record a voice memo</span></li>}
        <li><span className="welcome-pill"><span className="welcome-rec" aria-hidden="true" /><span className="welcome-rec-l">Record</span></span><span>Meetings: we offer to record when a call starts, or press Record at the top</span></li>
      </ul>
      <div className="welcome-sub eyebrow">In the sidebar</div>
      <dl className="welcome-map">
        <div><dt><Icons.folder />Folders</dt><dd>Projects you sort meetings into</dd></div>
        <div><dt><Icons.company />Companies</dt><dd>Who you met, by organisation</dd></div>
        <div><dt><Icons.account />People</dt><dd>Everyone you’ve met with</dd></div>
        <div><dt><Icons.tag />Tags</dt><dd>Labels to find things later</dd></div>
      </dl>
      <div className="welcome-acts">
        <button type="button" className="btn s sm" onClick={onOpenVault}><Icons.vault />Open your vault</button>
        <button type="button" className="btn g sm" onClick={onOpenSupport}><Icons.support />Get support</button>
        <button type="button" className="btn g sm" onClick={() => void call("app.openCommunity")}><Icons.discord />Join the Discord</button>
      </div>
    </WelcomeCard>
  );
}

/** Vault: what it holds, that it's yours, and where it lives on disk. */
export function VaultWelcome({ onReveal }: { onReveal: () => void }) {
  return (
    <WelcomeCard id="vault" label="vault tip" className="at-top" eyebrow={<><Icons.vault />Your vault</>} title={`Your backup, on ${thisDevice()}`}>
      <p className="welcome-p">
        This is your vault. We save every dictation, memo and meeting here as your backup. We can’t read any of it.
      </p>
      <div className="welcome-acts">
        <button type="button" className="btn s sm" onClick={onReveal}><Icons.folder />{revealLabel()}</button>
      </div>
    </WelcomeCard>
  );
}

const SECTION_COPY: Record<"folders" | "companies" | "people" | "tags", { eyebrow: string; icon: () => ReactNode; title: string; body: string }> = {
  folders: {
    eyebrow: "Folders", icon: Icons.folder,
    title: "Folders are your projects",
    body: "Sort meetings into them: drag a meeting onto a folder in the sidebar, or pick one from a meeting’s ⋯ menu.",
  },
  companies: {
    eyebrow: "Companies", icon: Icons.company,
    title: "Who you spoke to, by organisation",
    body: "Resonant groups the people in your meetings by their work email, so every meeting with a company lands here.",
  },
  people: {
    eyebrow: "People", icon: Icons.account,
    title: "One page for each person",
    body: "Everything you’ve recorded with someone collects here on its own. Open a meeting to see what you talked about.",
  },
  tags: {
    eyebrow: "Tags", icon: Icons.tag,
    title: "Tags are your labels",
    body: "Add tags to anything from its ⋯ menu, then search #name to find everything with that tag.",
  },
};

/** A one-paragraph card the first time you open a folder, company, person or tag. */
export function SectionWelcome({ section }: { section: keyof typeof SECTION_COPY }) {
  const c = SECTION_COPY[section];
  const Icon = c.icon;
  return (
    <WelcomeCard id={section} label={`${c.eyebrow.toLowerCase()} tip`} compact eyebrow={<><Icon />{c.eyebrow}</>} title={c.title}>
      <p className="welcome-p">{c.body}</p>
    </WelcomeCard>
  );
}
