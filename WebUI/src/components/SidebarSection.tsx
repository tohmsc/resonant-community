import { useEffect, useRef, useState, type DragEvent, type HTMLAttributes, type ReactNode } from "react";
import { COMPANY_MIME, ITEM_MIME } from "./dragMime";
import { Icons } from "./Icons";

/** Computes overflow edge flags for a scrollable sidebar section body. */
export function computeScrollFadeFlags(el: Pick<HTMLElement, "scrollTop" | "scrollHeight" | "clientHeight">) {
  return {
    moreAbove: el.scrollTop > 2,
    moreBelow: el.scrollTop + el.clientHeight < el.scrollHeight - 2,
  };
}

/** Dragging a meeting or company near the top or bottom edge scrolls the list. */
function scrollWhileDragging(e: DragEvent<HTMLElement>) {
  const { types } = e.dataTransfer;
  if (!types.includes(ITEM_MIME) && !types.includes(COMPANY_MIME)) return;
  const el = e.currentTarget;
  const rect = el.getBoundingClientRect();
  if (e.clientY - rect.top < 24) el.scrollTop -= 12;
  else if (rect.bottom - e.clientY < 24) el.scrollTop += 12;
}

const flag = (on: boolean) => (on ? "" : undefined);

/** The scrolling list: capped at 8 rows, faded where there is more, kept on the current row. */
function SectionBody({ id, ariaLabel, collapsed, activeKey, itemCount, children }: {
  id: string; ariaLabel: string; collapsed: boolean; activeKey?: string; itemCount: number; children: ReactNode;
}) {
  const ref = useRef<HTMLElement>(null);
  const [fade, setFade] = useState({ moreAbove: false, moreBelow: false });
  const syncFade = () => {
    if (!ref.current) return;
    const next = computeScrollFadeFlags(ref.current);
    setFade((prev) => (prev.moreAbove === next.moreAbove && prev.moreBelow === next.moreBelow ? prev : next));
  };

  useEffect(() => {
    if (!ref.current || typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(syncFade);
    observer.observe(ref.current);
    return () => observer.disconnect();
  }, [collapsed, itemCount]);

  useEffect(() => {
    if (collapsed || !activeKey) return;
    const active = ref.current?.querySelector<HTMLElement>("[aria-current]");
    if (typeof active?.scrollIntoView === "function") active.scrollIntoView({ block: "nearest", behavior: "smooth" });
  }, [collapsed, activeKey]);

  return (
    <nav className="nav nav-sec-body" id={id} ref={ref} aria-label={ariaLabel}
      data-more-above={flag(fade.moreAbove)} data-more-below={flag(fade.moreBelow)}
      onScroll={syncFade} onDragOver={scrollWhileDragging}>
      {children}
    </nav>
  );
}

/** Collapsible sidebar section. "label" is a quiet heading over its rows; "row" is itself
 *  a row on the nav grid (icon, name, chevron) that opens in place. */
export function SidebarSection({
  id, title, icon, variant = "label", collapsed, onToggleCollapse, totalCount, plusAction, ariaLabel, activeKey, itemCount, className = "", sectionDragProps, children,
}: {
  id: string;
  title: string;
  icon?: ReactNode;
  variant?: "label" | "row";
  collapsed: boolean;
  onToggleCollapse: () => void;
  totalCount?: number;
  plusAction?: ReactNode;
  ariaLabel: string;
  activeKey?: string;
  itemCount: number;
  className?: string;
  sectionDragProps?: HTMLAttributes<HTMLElement>;
  children: ReactNode;
}) {
  const bodyId = `nav-sec-${id}`;
  // Closed over the page you are on: the row itself says where you are.
  const holdsCurrent = variant === "row" && collapsed && activeKey !== undefined;
  return (
    <section className={`nav-sec nav-sec-${variant} ${className}`.trim()} data-ctx="sidebar-section" data-ctx-id={id} data-collapsed={flag(collapsed)} {...sectionDragProps}>
      <div className="nav-sec-h">
        <button type="button" className="nav-sec-toggle" aria-expanded={!collapsed} aria-controls={bodyId} aria-current={holdsCurrent || undefined} onClick={onToggleCollapse}>
          {icon && <span className="nav-sec-ic" aria-hidden="true">{icon}</span>}
          <span className="nav-sec-t">{title}</span>
        </button>
        {totalCount != null && <span className="nav-sec-c">{totalCount}</span>}
        <span className="nav-sec-tools">
          {plusAction}
          <button type="button" className="nav-sec-chev" tabIndex={-1} aria-label={`${collapsed ? "Expand" : "Collapse"} ${title}`} onClick={onToggleCollapse}>
            <Icons.chevDown />
          </button>
        </span>
      </div>
      <div className="nav-sec-wrap" data-collapsed={flag(collapsed)}>
        <div className="nav-sec-inner" inert={collapsed}>
          <SectionBody id={bodyId} ariaLabel={ariaLabel} collapsed={collapsed} activeKey={activeKey} itemCount={itemCount}>{children}</SectionBody>
        </div>
      </div>
    </section>
  );
}
