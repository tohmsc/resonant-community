import { useEffect, useId, type ReactNode, type RefObject } from "react";
import { Switch } from "@base-ui/react/switch";
import { Icons } from "./Icons";
import {
  isSlashShortcut,
  searchSettings,
  sectionSlug,
  settingsSidebarPages,
  type SettingsView,
} from "../settingsNav";
import "../settings-layout.css";

// The Settings design system. Every Settings page is built from these:
//
//   SettingsPageHeader   22px title, one muted line, an optional action on the right
//   SettingsSubviewHeader  "← Dictation" above a subview (Speech models, Vocabulary)
//   SettingsSection      title + line ABOVE a bordered card (optional action on the right)
//   SettingsRow          icon? + title + line on the left, the control on the right
//   SettingsNavRow       the same row as a button, ending in a chevron
//   SettingsAdvanced     the collapsed "Advanced" disclosure at the bottom of a page
//   SettingsSearchField  "Search settings…" with a / keycap
//
// Rows keep the `.set` class and cards keep `.set-card`, so every existing
// control style (selects, segmented controls, switches) carries over unchanged.

// ── chrome ─────────────────────────────────────────────────────────────────

/** "← Dictation": the way back from a subview to the page that opened it. */
export function SettingsSubviewHeader({ parentLabel, onBack }: { parentLabel: string; onBack: () => void }) {
  return (
    <nav className="sl-top" aria-label="Back">
      <button type="button" className="sl-back" onClick={onBack}>
        <span className="sl-back-ic" aria-hidden="true"><Icons.back /></span>
        {parentLabel}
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
  id,
  label,
}: {
  title: ReactNode;
  description?: ReactNode;
  icon?: ReactNode;
  checked: boolean;
  disabled?: boolean;
  onChange: (next: boolean) => void;
  id?: string;
  /** The switch's accessible name when the title isn't plain text. */
  label?: string;
}) {
  return (
    <SettingsRow title={title} description={description} icon={icon} id={id}>
      <Switch.Root className="sw" checked={checked} disabled={disabled} onCheckedChange={onChange} aria-label={label ?? (typeof title === "string" ? title : undefined)}>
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

/** The page header every Settings screen shares (string title and line). */
export function SettingsHead({ title, count, sub, onBack, actions }: { title: string; count?: string; sub?: string; onBack?: () => void; actions?: ReactNode }) {
  return <SettingsPageHeader title={title} count={count} sub={sub} onBack={onBack} actions={actions} />;
}

// ── advanced ───────────────────────────────────────────────────────────────

/** Everything a page doesn't need every day, folded into one "Advanced" disclosure
 *  at the bottom. Collapsed by default; search hits and deep links open it
 *  (revealAnchor). Uncontrolled on purpose so React never closes it again. */
export function SettingsAdvanced({
  description = "Less common options. Nothing here needs changing for Resonant to work well.",
  id = "sec-advanced",
  children,
}: {
  description?: ReactNode;
  id?: string;
  children: ReactNode;
}) {
  return (
    <details className="sl-adv" id={id}>
      <summary className="sl-adv-sum">
        <span className="sl-adv-w">
          <span className="sl-adv-title">Advanced</span>
          <span className="sl-adv-sub">{description}</span>
        </span>
        <span className="sl-adv-chev" aria-hidden="true"><Icons.chevDown /></span>
      </summary>
      <div className="sl-adv-body set-body">{children}</div>
    </details>
  );
}

// ── merged controls ────────────────────────────────────────────────────────

/** A segmented control for one choice that may stand for several stored settings.
 *  When the stored settings match no option it shows a pressed, read-only
 *  "Custom" segment, so nothing you set elsewhere is silently overwritten. */
export function PresetSegmented<T extends string>({
  label,
  value,
  options,
  disabled,
  onChange,
}: {
  label: string;
  value: T | "custom" | null;
  options: readonly { id: T; label: string }[];
  disabled?: boolean;
  onChange: (next: T) => void;
}) {
  return (
    <div className="set-seg" role="group" aria-label={label}>
      {options.map((o) => (
        <button
          key={o.id}
          type="button"
          className="set-seg-btn"
          aria-pressed={value === o.id}
          disabled={disabled}
          onClick={() => { if (value !== o.id) onChange(o.id); }}
        >
          {o.label}
        </button>
      ))}
      {value === "custom" && (
        <span className="set-seg-btn sl-seg-custom" aria-pressed="true" role="button" aria-disabled="true" data-tip="Your settings for this differ from every option. Pick one to replace them.">
          Custom
        </span>
      )}
    </div>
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

/** The Settings sidebar body: six pages, filtered by `query`, plus matching sections
 *  (Advanced ones labelled so you know they open a collapsed section). */
export function SettingsSidebarNav({
  query,
  current,
  onOpen,
}: {
  query: string;
  current: SettingsView;
  onOpen: (page: SettingsView, anchor?: string | null) => void;
}) {
  const searching = query.trim().length > 0;
  const result = searchSettings(query);
  const pages = searching ? result.pages : settingsSidebarPages();
  return (
    <>
      {pages.length > 0 && (
        <nav className="nav sl-side-pages" aria-label="Settings pages">
          {pages.map((pg) => (
            <button key={pg.id} type="button" aria-current={current === pg.id ? "page" : undefined} onClick={() => onOpen(pg.id as SettingsView)}>
              {pg.icon()}<span className="nav-l">{pg.label}</span>
            </button>
          ))}
        </nav>
      )}
      {searching && result.sections.length > 0 && (
        <div className="sl-side-group">
          <div className="nav-h nav-sec-t" id="side-settings-sections">Sections</div>
          <nav className="nav sl-side-hits" aria-labelledby="side-settings-sections">
            {result.sections.map((s) => (
              <button
                key={`${s.page}:${s.label}`}
                type="button"
                onClick={() => onOpen(s.page, s.anchor ?? null)}
                aria-label={`${s.label}, ${s.pageLabel}${s.advanced ? ", Advanced" : ""}`}
              >
                <Icons.search />
                <span className="nav-l">{s.label}</span>
                <span className="c">{s.advanced ? `${s.pageLabel} · Advanced` : s.pageLabel}</span>
              </button>
            ))}
          </nav>
        </div>
      )}
      {searching && pages.length === 0 && result.sections.length === 0 && (
        <p className="sl-side-empty" role="status">No settings match “{query.trim()}”.</p>
      )}
    </>
  );
}

export { firstSettingsMatch } from "../settingsNav";
