import { useEffect, useState, type ReactNode } from "react";
import { Menu } from "@base-ui/react/menu";
import { ContextMenu } from "@base-ui/react/context-menu";
import { Icons } from "./Icons";

export type MenuEntry =
  | {
      type: "item";
      id?: string;
      label: string;
      icon?: ReactNode;
      shortcut?: string;
      hint?: string;
      danger?: boolean;
      disabled?: boolean;
      onSelect?: () => void;
    }
  | {
      type: "checkbox";
      id?: string;
      label: string;
      checked: boolean;
      disabled?: boolean;
      hint?: string;
      onCheckedChange: (checked: boolean) => void;
    }
  | {
      type: "radio";
      id?: string;
      label?: string;
      value: string;
      options: { value: string; label: string; icon?: ReactNode; hint?: string; disabled?: boolean }[];
      onValueChange: (value: string) => void;
    }
  | {
      type: "submenu";
      id?: string;
      label: string;
      icon?: ReactNode;
      disabled?: boolean;
      entries: MenuEntry[];
    }
  | { type: "label"; label: string }
  | { type: "hint"; text: string }
  | { type: "separator" };

export interface MenuSpec {
  entries: MenuEntry[];
}

export type ResolveContextMenu = (
  kind: string,
  id: string,
  element: HTMLElement
) => MenuSpec | null;

/** Shared recursive renderer for both right-click context menus and `⋯` triggers. */
export function MenuSpecItems({ entries, prefix = "m" }: { entries: MenuEntry[]; prefix?: string }) {
  return (
    <>
      {entries.map((entry, idx) => {
        const key = `${prefix}-${idx}`;
        switch (entry.type) {
          case "separator":
            return <Menu.Separator key={key} className="msep" />;
          case "label":
            return (
              <div key={key} className="menu-label" role="presentation">
                {entry.label}
              </div>
            );
          case "hint":
            return (
              <div key={key} className="menu-hint">
                {entry.text}
              </div>
            );
          case "item":
            return (
              <Menu.Item
                key={entry.id ?? key}
                className={"mi" + (entry.danger ? " danger" : "")}
                disabled={entry.disabled}
                onClick={() => entry.onSelect?.()}
              >
                {entry.icon}
                <span>{entry.label}</span>
                {(entry.shortcut || entry.hint) && (
                  <small>{entry.shortcut ?? entry.hint}</small>
                )}
              </Menu.Item>
            );
          case "checkbox":
            return (
              <Menu.CheckboxItem
                key={entry.id ?? key}
                className="mi"
                checked={entry.checked}
                disabled={entry.disabled}
                onCheckedChange={(checked) => entry.onCheckedChange(Boolean(checked))}
                closeOnClick={false}
              >
                <span className="mi-check" aria-hidden="true">
                  {entry.checked && <Icons.check />}
                </span>
                <span>{entry.label}</span>
                {entry.hint && <small>{entry.hint}</small>}
              </Menu.CheckboxItem>
            );
          case "radio":
            return (
              <Menu.Group key={entry.id ?? key}>
                {entry.label && (
                  <Menu.GroupLabel className="menu-label">{entry.label}</Menu.GroupLabel>
                )}
                <Menu.RadioGroup
                  value={entry.value}
                  onValueChange={(v: string) => entry.onValueChange(v)}
                >
                  {entry.options.map((opt) => (
                    <Menu.RadioItem
                      key={opt.value}
                      value={opt.value}
                      className="mi"
                      disabled={opt.disabled}
                      closeOnClick
                    >
                      <span className="mi-check" aria-hidden="true">
                        {entry.value === opt.value && <Icons.check />}
                      </span>
                      {opt.icon}
                      <span>{opt.label}</span>
                      {opt.hint && <small>{opt.hint}</small>}
                    </Menu.RadioItem>
                  ))}
                </Menu.RadioGroup>
              </Menu.Group>
            );
          case "submenu":
            return (
              <Menu.SubmenuRoot key={entry.id ?? key}>
                <Menu.SubmenuTrigger className="mi" disabled={entry.disabled}>
                  {entry.icon}
                  <span>{entry.label}</span>
                  <small className="mi-sub" aria-hidden="true">
                    <Icons.chev />
                  </small>
                </Menu.SubmenuTrigger>
                <Menu.Portal>
                  <Menu.Positioner side="right" align="start" sideOffset={-4} collisionPadding={8}>
                    <Menu.Popup className="menu">
                      <MenuSpecItems entries={entry.entries} prefix={`${key}-sub`} />
                    </Menu.Popup>
                  </Menu.Positioner>
                </Menu.Portal>
              </Menu.SubmenuRoot>
            );
        }
      })}
    </>
  );
}

/** Button-triggered menu rendered from a `MenuSpec` (always identical to right-click). */
export function MenuSpecButton({
  spec,
  triggerClassName = "row-act",
  ariaLabel,
  icon = <Icons.more />,
  side = "bottom",
  align = "end",
}: {
  spec: MenuSpec | null;
  triggerClassName?: string;
  ariaLabel: string;
  icon?: ReactNode;
  side?: "top" | "bottom" | "left" | "right";
  align?: "start" | "center" | "end";
}) {
  if (!spec || spec.entries.length === 0) return null;
  return (
    <Menu.Root>
      <Menu.Trigger
        className={triggerClassName}
        aria-label={ariaLabel}
        onClick={(e) => e.stopPropagation()}
      >
        {icon}
      </Menu.Trigger>
      <Menu.Portal>
        <Menu.Positioner side={side} align={align} sideOffset={4} collisionPadding={8}>
          <Menu.Popup className="menu">
            <MenuSpecItems entries={spec.entries} />
          </Menu.Popup>
        </Menu.Positioner>
      </Menu.Portal>
    </Menu.Root>
  );
}

/** Returns true when a right-click should fall through to WKWebView's native
 *  menu (inputs, textareas, contenteditable, or an active non-empty selection). */
export function shouldUseNativeContextMenu(
  target: EventTarget | null,
  selection: Selection | null = typeof window !== "undefined" ? window.getSelection() : null
): boolean {
  const el = target instanceof Element
    ? target
    : target instanceof Node
      ? target.parentElement
      : null;
  if (el?.closest("input, textarea, select, [contenteditable='true'], [contenteditable='plaintext-only'], [contenteditable='']")) {
    return true;
  }
  if (!selection || selection.isCollapsed || !selection.toString().trim()) {
    return false;
  }
  if (target instanceof Node) {
    try {
      for (let i = 0; i < selection.rangeCount; i++) {
        const range = selection.getRangeAt(i);
        if (typeof range.intersectsNode === "function") {
          if (range.intersectsNode(target)) return true;
        } else {
          const container = range.commonAncestorContainer;
          const containerEl = container instanceof Element ? container : container.parentElement;
          if (el && containerEl && (containerEl.contains(el) || el.contains(containerEl))) {
            return true;
          }
        }
      }
    } catch {
      // ignore range errors
    }
    if (selection.rangeCount === 0 && typeof selection.containsNode === "function" && selection.containsNode(target, true)) {
      return true;
    }
  }
  return false;
}

/** Resolves `(kind, id, element)` from the nearest `[data-ctx]` ancestor. */
export function findContextTarget(target: EventTarget | null): {
  kind: string;
  id: string;
  element: HTMLElement;
} | null {
  const el = target instanceof Element
    ? target
    : target instanceof Node
      ? target.parentElement
      : null;
  const match = el?.closest<HTMLElement>("[data-ctx]");
  if (!match) return null;
  const kind = match.getAttribute("data-ctx") ?? "";
  if (!kind) return null;
  return {
    kind,
    id: match.getAttribute("data-ctx-id") ?? "",
    element: match,
  };
}

interface OpenMenuState {
  kind: string;
  id: string;
  spec: MenuSpec;
  refreshKey: unknown;
  target: HTMLElement;
  anchor: { getBoundingClientRect: () => DOMRect };
}

function pointAnchor(x: number, y: number): { getBoundingClientRect: () => DOMRect } {
  return {
    getBoundingClientRect: () => DOMRect.fromRect({ x, y, width: 0, height: 0 }),
  };
}

function resolveOpenMenuSpec(
  openMenu: OpenMenuState | null,
  refreshKey: unknown,
  resolveMenu: ResolveContextMenu,
): MenuSpec | null {
  if (!openMenu) return null;
  if (!openMenu.target.isConnected) return null;
  if (Object.is(openMenu.refreshKey, refreshKey)) return openMenu.spec;
  const currentId = openMenu.target.getAttribute("data-ctx-id") ?? openMenu.id;
  const spec = resolveMenu(openMenu.kind, currentId, openMenu.target);
  return spec && spec.entries.length > 0 ? spec : null;
}

/** App-wide right-click and Shift-F10 host. Uses Base UI ContextMenu while
 *  preserving native menus for editable fields & selections and suppressing
 *  WKWebView's menu on blank app chrome. */
export function AppContextMenuHost({
  resolveMenu,
  refreshKey,
  children,
}: {
  resolveMenu: ResolveContextMenu;
  refreshKey?: unknown;
  children: ReactNode;
}) {
  const [openMenu, setOpenMenu] = useState<OpenMenuState | null>(null);
  const activeSpec = resolveOpenMenuSpec(openMenu, refreshKey, resolveMenu);
  const activeMenu = openMenu && activeSpec ? openMenu : null;

  useEffect(() => {
    if (!openMenu) return;
    if (activeSpec && openMenu.target.isConnected) return;
    let cancelled = false;
    queueMicrotask(() => {
      if (!cancelled) setOpenMenu(null);
    });
    return () => {
      cancelled = true;
    };
  });

  useEffect(() => {
    const el = activeMenu?.target;
    if (!el) return;
    el.setAttribute("data-ctx-open", "");
    return () => {
      el.removeAttribute("data-ctx-open");
    };
  }, [activeMenu]);

  useEffect(() => {
    if (!activeMenu) return;
    const onScroll = (e: Event) => {
      const target = e.target;
      if (target instanceof Element && target.closest(".menu")) return;
      setOpenMenu(null);
    };
    const onBlur = () => setOpenMenu(null);
    window.addEventListener("scroll", onScroll, true);
    window.addEventListener("blur", onBlur);
    return () => {
      window.removeEventListener("scroll", onScroll, true);
      window.removeEventListener("blur", onBlur);
    };
  }, [activeMenu]);

  const openForElement = (target: HTMLElement, x: number, y: number) => {
    const kind = target.getAttribute("data-ctx") ?? "";
    const id = target.getAttribute("data-ctx-id") ?? "";
    if (!kind) return;
    const spec = resolveMenu(kind, id, target);
    if (!spec || spec.entries.length === 0) {
      setOpenMenu(null);
      return;
    }
    setOpenMenu({ kind, id, spec, refreshKey, target, anchor: pointAnchor(x, y) });
  };

  const handleContextMenuCapture = (e: React.MouseEvent) => {
    if (shouldUseNativeContextMenu(e.target)) {
      return;
    }
    const targetEl = e.target instanceof Element ? e.target : e.target instanceof Node ? e.target.parentElement : null;
    if (targetEl?.closest("[data-ctx-ignore]")) {
      setOpenMenu(null);
      return;
    }
    e.preventDefault();
    const ctx = findContextTarget(e.target);
    if (!ctx) {
      setOpenMenu(null);
      return;
    }
    openForElement(ctx.element, e.clientX, e.clientY);
  };

  const handleKeyDownCapture = (e: React.KeyboardEvent) => {
    const isShiftF10 = e.shiftKey && e.key === "F10" && !e.metaKey && !e.ctrlKey && !e.altKey;
    const isContextKey = e.key === "ContextMenu";
    if (!isShiftF10 && !isContextKey) return;
    const targetEl = e.target instanceof Element ? e.target : null;
    if (targetEl?.closest("input, textarea, select, [contenteditable='true']")) return;
    const ctx = findContextTarget(e.target);
    if (!ctx) return;
    const rect = ctx.element.getBoundingClientRect();
    e.preventDefault();
    openForElement(ctx.element, rect.left + 8, rect.bottom + 2);
  };

  return (
    <div
      className="ctx-host"
      onContextMenuCapture={handleContextMenuCapture}
      onKeyDownCapture={handleKeyDownCapture}
    >
      {children}
      <ContextMenu.Root
        open={activeMenu !== null}
        onOpenChange={(next, details) => {
          if (!next) {
            const target = activeMenu?.target;
            setOpenMenu(null);
            if (details.reason === "escape-key" && target?.isConnected) {
              requestAnimationFrame(() => {
                const focusTarget = target.matches("button, [tabindex]")
                  ? target
                  : target.querySelector<HTMLElement>("button, [tabindex]");
                focusTarget?.focus({ preventScroll: true });
              });
            }
          }
        }}
      >
        <Menu.Portal>
          <ContextMenu.Positioner
            anchor={activeMenu?.anchor ?? null}
            side="bottom"
            align="start"
            sideOffset={2}
            collisionPadding={8}
            style={{ zIndex: 80 }}
          >
            <ContextMenu.Popup className="menu">
              {activeSpec && <MenuSpecItems entries={activeSpec.entries} prefix="ctx" />}
            </ContextMenu.Popup>
          </ContextMenu.Positioner>
        </Menu.Portal>
      </ContextMenu.Root>
    </div>
  );
}
