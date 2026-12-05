import { useEffect, useId, type ReactNode, type RefObject } from "react";
import { Switch } from "@base-ui/react/switch";
import { Icons } from "./Icons";
import {
  isSlashShortcut,
  searchSettings,
  sectionSlug,
  settingsNavGroups,
  settingsPageMeta,
  SETTINGS_PAGES,
  type SettingsPage,
} from "../settingsNav";
import "../settings-layout.css";

// The Settings design system. Every Settings page is built from these:
//
//   SettingsTopBar       Settings / Dictation breadcrumb, and ← Back to settings
//   SettingsPageHeader   22px title, one muted line, an optional action on the right
//   SettingsSection      title + line ABOVE a bordered card (optional action on the right)
//   SettingsRow          icon? + title + line on the left, the control on the right
//   SettingsNavRow       the same row as a button, ending in a chevron
//   SettingsOverview     the Settings home: every page as a nav row, grouped
//   SettingsSearchField  "Search settings…" with a / keycap
//
// Rows keep the `.set` class and cards keep `.set-card`, so every existing
// control style (selects, segmented controls, switches) carries over unchanged.

// ── chrome ─────────────────────────────────────────────────────────────────

const SUB_LABEL: Partial<Record<SettingsPage, string>> = { writing: "Writing", vocabulary: "Vocabulary", diagnostics: "Diagnostics" };

/** The trail above every Settings page: "Settings / Dictation", and a way back to the overview. */
export function SettingsTopBar({ page, onOverview }: { page: SettingsPage; onOverview: () => void }) {
  const meta = settingsPageMeta(page);
  const sub = SUB_LABEL[page];
  if (page === "overview") {
    return (
      <nav className="sl-top" aria-label="Breadcrumb">
        <ol className="sl-crumbs"><li aria-current="page">Settings</li></ol>
      </nav>
    );
  }
  return (
    <nav className="sl-top" aria-label="Breadcrumb">
      <ol className="sl-crumbs">
        <li><button type="button" className="sl-crumb" onClick={onOverview}>Settings</button></li>
        <li aria-current={sub ? undefined : "page"}>{meta.label}</li>
        {sub && <li aria-current="page">{sub}</li>}
      </ol>
      <button type="button" className="sl-back" onClick={onOverview}>
        <span className="sl-back-ic" aria-hidden="true"><Icons.back /></span>
        Back to settings
      </button>
    </nav>
  );
}

/** Page title (22px), one muted line, and an optional action on the right. */
export function SettingsPageHeader({
  title,
  count,
  sub,
  actions,
  onBack,
  backLabel = "Back to Home",
}: {
  title: ReactNode;
  count?: string;
  sub?: ReactNode;
  actions?: ReactNode;
  /** Only when the sidebar is hidden, so there's still a visible way out. */
  onBack?: () => void;
  backLabel?: string;
}) {
  return (
    <div className="scr-head sl-head">
      <div className="scr-head-main">
        {onBack && (
          <button className="scr-back" type="button" onClick={onBack}>
            <Icons.back />
            {backLabel}
          </button>
        )}
        <h1>{title}{count && <> <span>{count}</span></>}</h1>
        {sub && <p className="scr-sub">{sub}</p>}
      </div>
      {actions && <div className="sl-head-actions">{actions}</div>}
    </div>
  );
}

// ── sections and rows ──────────────────────────────────────────────────────

/** A titled group of settings: the title and one line sit above a bordered card. */
export function SettingsSection({
  title,
  description,
  action,
  id,
  className,
  cardClassName,
  bare,
  children,
}: {
  title?: ReactNode;
  description?: ReactNode;
  /** A button or badge on the right of the title row. */
  action?: ReactNode;
  /** Defaults to `sec-` + the title's slug, so search and deep links can land here. */
  id?: string;
  className?: string;
  cardClassName?: string;
  /** Children render without the card (for showcases that bring their own surface). */
  bare?: boolean;
  children?: ReactNode;
}) {
  const headingId = useId();
  const anchor = id ?? (typeof title === "string" ? `sec-${sectionSlug(title)}` : undefined);
  const hasHead = Boolean(title || description || action);
  return (
    <section className={"sl-sec" + (className ? ` ${className}` : "")} id={anchor} aria-labelledby={title ? headingId : undefined}>
      {hasHead && (
        <div className="sl-sec-h">
          <div className="sl-sec-hw">
            {title && <h2 className="sl-sec-title" id={headingId}>{title}</h2>}
            {description && <p className="sl-sec-sub">{description}</p>}
          </div>
          {action && <div className="sl-sec-act">{action}</div>}
        </div>
      )}
      {bare ? children : <div className={"set-card sl-card" + (cardClassName ? ` ${cardClassName}` : "")}>{children}</div>}
    </section>
  );
}

/** A rounded icon badge for rows and overview cards. */
export function SettingsIcon({ children }: { children: ReactNode }) {
  return <span className="sl-ic" aria-hidden="true">{children}</span>;
}

/** One setting: optional icon, title and one line on the left; the control on the right. */
export function SettingsRow({
  title,
  description,
  icon,
  children,
  id,
  className,
  stack,
}: {
  title: ReactNode;
  description?: ReactNode;
  icon?: ReactNode;
  /** The control: switch, select, segmented control, button or badge. */
  children?: ReactNode;
  id?: string;
  className?: string;
  /** Put the control under the text (wide segmented controls, inputs). */
  stack?: boolean;
}) {
  const text = (
    <div>
      <b>{title}</b>
      {description && <small>{description}</small>}
    </div>
  );
  return (
    <div className={"set sl-row" + (stack ? " set-stack" : "") + (className ? ` ${className}` : "")} id={id}>
      {icon ? <div className="set-lead"><SettingsIcon>{icon}</SettingsIcon>{text}</div> : text}
      {children}
    </div>
  );
}

/** A row with a switch. */
export function SettingsToggleRow({
  title,
  description,
  icon,
  checked,
  disabled,
  onChange,
}: {
  title: string;
  description?: ReactNode;
  icon?: ReactNode;
  checked: boolean;
  disabled?: boolean;
  onChange: (next: boolean) => void;
}) {
  return (
    <SettingsRow title={title} description={description} icon={icon}>
      <Switch.Root className="sw" checked={checked} disabled={disabled} onCheckedChange={onChange} aria-label={title}>
        <Switch.Thumb className="sw-th" />
      </Switch.Root>
    </SettingsRow>
  );
}

/** A row that opens something: icon, title, one line, an optional value, and a chevron. */
export function SettingsNavRow({
  title,
  description,
  icon,
  meta,
  onClick,
  current,
}: {
  title: ReactNode;
  description?: ReactNode;
  icon?: ReactNode;
  /** A short value or status before the chevron ("English · German"). */
  meta?: ReactNode;
  onClick: () => void;
  current?: boolean;
}) {
  return (
    <button type="button" className="sl-nav-row" onClick={onClick} aria-current={current ? "page" : undefined}>
      {icon && <SettingsIcon>{icon}</SettingsIcon>}
      <span className="sl-nav-w">
        <b>{title}</b>
        {description && <small>{description}</small>}
      </span>
      {meta && <span className="sl-nav-meta">{meta}</span>}
      <span className="sl-chev" aria-hidden="true"><Icons.chev /></span>
    </button>
  );
}

// ── overview ───────────────────────────────────────────────────────────────

/** Settings home: every page under its group, as rows you can open. */
export function SettingsOverview({
  onOpen,
  meta,
}: {
  onOpen: (page: SettingsPage, anchor?: string | null) => void;
  /** Optional live value per page, shown before the chevron. */
  meta?: Partial<Record<SettingsPage, ReactNode>>;
}) {
  const overview = SETTINGS_PAGES.find((p) => p.id === "overview")!;
  return (
    <section className="col set-page sl-page sl-overview">
      <SettingsPageHeader title={overview.title} sub={overview.sub} />
      <div className="set-body">
        {settingsNavGroups().map((g) => (
          <SettingsSection key={g.id} id={`sec-group-${g.id}`} title={g.label} description={g.sub} cardClassName="sl-nav-card">
            {g.pages.map((p) => (
              <SettingsNavRow key={p.id} icon={p.icon()} title={p.label} description={p.blurb} meta={meta?.[p.id]} onClick={() => onOpen(p.id)} />
            ))}
          </SettingsSection>
        ))}
      </div>
    </section>
  );
}

// ── search ─────────────────────────────────────────────────────────────────

/** "Search settings…" with a / keycap. Press / anywhere outside a text field to focus it. */
export function SettingsSearchField({
  value,
  onChange,
  inputRef,
  onEnter,
}: {
  value: string;
  onChange: (next: string) => void;
  inputRef: RefObject<HTMLInputElement | null>;
  /** Enter opens the first match. */
  onEnter?: () => void;
}) {
  return (
    <label className="search sl-search">
      <Icons.search />
      <input
        ref={inputRef}
        type="search"
        placeholder="Search settings…"
        aria-label="Search settings"
        value={value}
        onChange={(e) => onChange(e.target.value)}
        onKeyDown={(e) => {
          if (e.key === "Escape" && value) { e.preventDefault(); e.stopPropagation(); onChange(""); }
          else if (e.key === "Enter" && onEnter) { e.preventDefault(); onEnter(); }
        }}
      />
      {value ? (
        <button type="button" className="sl-search-x" aria-label="Clear search" onClick={() => { onChange(""); inputRef.current?.focus(); }}>
          <Icons.x />
        </button>
      ) : (
        <kbd className="sl-kbd" aria-hidden="true">/</kbd>
      )}
    </label>
  );
}

/** Focus `ref` when "/" is pressed outside any text field, while `enabled`. */
export function useSlashToFocus(ref: RefObject<HTMLInputElement | null>, enabled: boolean) {
  useEffect(() => {
    if (!enabled) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.defaultPrevented || !isSlashShortcut(e, e.target)) return;
      if (!ref.current) return;
      e.preventDefault();
      ref.current.focus();
      ref.current.select();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [ref, enabled]);
}

/** The Settings sidebar body: grouped pages, filtered by `query`, plus matching sections. */
export function SettingsSidebarNav({
  query,
  current,
  onOpen,
}: {
  query: string;
  current: SettingsPage;
  onOpen: (page: SettingsPage, anchor?: string | null) => void;
}) {
  const result = searchSettings(query);
  const groups = settingsNavGroups(result.pages);
  const searching = query.trim().length > 0;
  return (
    <>
      {groups.map((g) => (
        <div className="sl-side-group" key={g.id}>
          <div className="nav-h eyebrow" id={`side-settings-${g.id}`}>{g.label}</div>
          <nav className="nav" aria-labelledby={`side-settings-${g.id}`}>
            {g.pages.map((pg) => (
              <button key={pg.id} type="button" aria-current={current === pg.id ? "page" : undefined} onClick={() => onOpen(pg.id)}>
                {pg.icon()}<span className="nav-l">{pg.label}</span>
              </button>
            ))}
          </nav>
        </div>
      ))}
      {searching && result.sections.length > 0 && (
        <div className="sl-side-group">
          <div className="nav-h eyebrow" id="side-settings-sections">Sections</div>
          <nav className="nav sl-side-hits" aria-labelledby="side-settings-sections">
            {result.sections.map((s) => (
              <button key={`${s.page}:${s.label}`} type="button" onClick={() => onOpen(s.page, s.anchor ?? null)}>
                <Icons.search />
                <span className="nav-l">{s.label}</span>
                <span className="c">{s.pageLabel}</span>
              </button>
            ))}
          </nav>
        </div>
      )}
      {searching && groups.length === 0 && result.sections.length === 0 && (
        <p className="sl-side-empty" role="status">No settings match “{query.trim()}”.</p>
      )}
    </>
  );
}

/** First match for Enter in the search field. */
export function firstSettingsMatch(query: string): { page: SettingsPage; anchor: string | null } | null {
  const r = searchSettings(query);
  if (r.pages[0]) return { page: r.pages[0].id, anchor: null };
  if (r.sections[0]) return { page: r.sections[0].page, anchor: r.sections[0].anchor ?? null };
  return null;
}
