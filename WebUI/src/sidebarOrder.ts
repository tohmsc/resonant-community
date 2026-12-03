import type { SidebarOrder, SidebarSection, SidebarSortMode } from "./bridge";

export const DEFAULT_SIDEBAR_ORDER: SidebarOrder = {
  sort: {
    folders: "az",
    companies: "az",
    people: "count",
    tags: "count",
  },
  customOrder: {
    folders: [],
    companies: [],
    people: [],
    tags: [],
  },
  hidden: {
    companies: [],
    people: [],
  },
};

export function normalizeSidebarOrder(order?: Partial<SidebarOrder> | null): SidebarOrder {
  return {
    sort: {
      folders: order?.sort?.folders ?? DEFAULT_SIDEBAR_ORDER.sort.folders,
      companies: order?.sort?.companies ?? DEFAULT_SIDEBAR_ORDER.sort.companies,
      people: order?.sort?.people ?? DEFAULT_SIDEBAR_ORDER.sort.people,
      tags: order?.sort?.tags ?? DEFAULT_SIDEBAR_ORDER.sort.tags,
    },
    customOrder: {
      folders: [...(order?.customOrder?.folders ?? [])],
      companies: [...(order?.customOrder?.companies ?? [])],
      people: [...(order?.customOrder?.people ?? [])],
      tags: [...(order?.customOrder?.tags ?? [])],
    },
    hidden: {
      companies: [...(order?.hidden?.companies ?? [])],
      people: [...(order?.hidden?.people ?? [])],
    },
  };
}

function deduplicate(ids: string[]): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  for (const raw of ids) {
    const trimmed = raw.trim();
    if (!trimmed || seen.has(trimmed)) continue;
    seen.add(trimmed);
    out.push(trimmed);
  }
  return out;
}

function bareCompanyKey(raw: string): string {
  const lower = raw.trim().toLowerCase();
  return lower.startsWith("co_dom_") ? lower.slice(7) : lower;
}

/** A drag only sends the rows you can see. Hidden items keep their old slots,
 *  so showing one again puts it back where it was. Mirrors Swift's
 *  `SidebarOrderStore.keepingHidden`. */
export function keepHidden(
  order: string[],
  previous: readonly string[],
  hidden: readonly string[],
  options?: { companyKeys?: boolean; canonicalKey?: (key: string) => string },
): string[] {
  if (hidden.length === 0) return order;
  const companyKeys = Boolean(options?.companyKeys);
  const canonicalKey = options?.canonicalKey;
  const normalize = (k: string) => {
    const trimmed = k.trim();
    if (canonicalKey) return canonicalKey(trimmed).trim().toLowerCase();
    return companyKeys ? bareCompanyKey(trimmed) : trimmed.toLowerCase();
  };
  const hiddenNorm = new Set(hidden.map(normalize).filter(Boolean));
  const presentNorm = new Set(order.map(normalize).filter(Boolean));
  const result = [...order];
  previous.forEach((key, index) => {
    const nk = normalize(key);
    if (!nk || !hiddenNorm.has(nk) || presentNorm.has(nk)) return;
    presentNorm.add(nk);
    result.splice(Math.min(index, result.length), 0, key);
  });
  return result;
}

export function applySidebarOrderUpdate(
  current: SidebarOrder,
  update: { section: SidebarSection; sort?: SidebarSortMode; order?: string[] },
  options?: { canonicalCompanyKey?: (key: string) => string },
): SidebarOrder {
  const next = normalizeSidebarOrder(current);
  if (update.order) {
    const hidden = update.section === "companies" || update.section === "people" ? next.hidden![update.section] : [];
    next.customOrder[update.section] = keepHidden(
      deduplicate(update.order),
      current.customOrder[update.section] ?? [],
      hidden,
      {
        companyKeys: update.section === "companies",
        canonicalKey: update.section === "companies" ? options?.canonicalCompanyKey : undefined,
      },
    );
    next.sort[update.section] = update.sort ?? "custom";
  } else if (update.sort) {
    next.sort[update.section] = update.sort;
  }
  return next;
}

function compareName(a: string, b: string): number {
  const cmp = a.localeCompare(b, undefined, { sensitivity: "accent" });
  if (cmp !== 0) return cmp;
  return a < b ? -1 : a > b ? 1 : 0;
}

function compareRecent(a: string | null | undefined, b: string | null | undefined): number {
  const la = a ?? "";
  const lb = b ?? "";
  if (la === lb) return 0;
  if (!la) return 1;
  if (!lb) return -1;
  return la > lb ? -1 : 1;
}

/** Sorts sidebar items identically to Swift's `WebUIBridge.sortSidebarItems`. */
export function sortSidebarItems<T>(
  items: readonly T[],
  options: {
    mode: SidebarSortMode;
    customOrder: readonly string[];
    limit?: number;
    key: (item: T) => string;
    name: (item: T) => string;
    count: (item: T) => number;
    lastAt: (item: T) => string | null | undefined;
  },
): T[] {
  const { mode, customOrder, limit, key, name, count, lastAt } = options;

  const byAZ = (a: T, b: T) =>
    compareName(name(a), name(b)) ||
    compareRecent(lastAt(a), lastAt(b)) ||
    count(b) - count(a) ||
    (key(a) < key(b) ? -1 : key(a) > key(b) ? 1 : 0);

  const byRecent = (a: T, b: T) =>
    compareRecent(lastAt(a), lastAt(b)) ||
    count(b) - count(a) ||
    compareName(name(a), name(b)) ||
    (key(a) < key(b) ? -1 : key(a) > key(b) ? 1 : 0);

  const byCount = (a: T, b: T) =>
    count(b) - count(a) ||
    compareRecent(lastAt(a), lastAt(b)) ||
    compareName(name(a), name(b)) ||
    (key(a) < key(b) ? -1 : key(a) > key(b) ? 1 : 0);

  if (mode === "count") {
    const sorted = [...items].sort(byCount);
    return limit !== undefined ? sorted.slice(0, limit) : sorted;
  }
  if (mode === "recent") {
    const sorted = [...items].sort(byRecent);
    return limit !== undefined ? sorted.slice(0, limit) : sorted;
  }
  if (mode === "az") {
    const candidates = limit !== undefined && items.length > limit ? [...items].sort(byCount).slice(0, limit) : [...items];
    return candidates.sort(byAZ);
  }

  // custom
  const rank = new Map<string, number>();
  customOrder.forEach((id, idx) => {
    if (!rank.has(id)) rank.set(id, idx);
  });
  const ordered = items.filter((item) => rank.has(key(item))).sort((a, b) => rank.get(key(a))! - rank.get(key(b))!);
  const remaining = items.filter((item) => !rank.has(key(item)));
  if (limit !== undefined) {
    const budget = Math.max(0, limit - ordered.length);
    const extra = remaining.length > budget
      ? [...remaining].sort(byCount).slice(0, budget).sort(byAZ)
      : [...remaining].sort(byAZ);
    return [...ordered, ...extra].slice(0, limit);
  }
  return [...ordered, ...remaining.sort(byAZ)];
}

/** Moves `draggedId` before or after `targetId` in `currentIds`.
 *  Returns `null` when the move leaves the order unchanged. */
export function reorderIds(
  currentIds: readonly string[],
  draggedId: string,
  targetId: string,
  position: "before" | "after",
): string[] | null {
  if (!draggedId || !targetId || draggedId === targetId) return null;
  const fromIndex = currentIds.indexOf(draggedId);
  if (fromIndex < 0 || !currentIds.includes(targetId)) return null;

  const without = currentIds.filter((id) => id !== draggedId);
  const targetIndex = without.indexOf(targetId);
  if (targetIndex < 0) return null;

  const insertIndex = position === "before" ? targetIndex : targetIndex + 1;
  const next = [...without.slice(0, insertIndex), draggedId, ...without.slice(insertIndex)];
  if (next.length === currentIds.length && next.every((id, i) => id === currentIds[i])) return null;
  return next;
}
