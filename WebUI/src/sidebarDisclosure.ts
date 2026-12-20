import { useCallback, useMemo, useState } from "react";

// What is open in the sidebar, and what gets remembered: the four sections, and
// the companies nested under each project.

const ALL_SECTIONS = ["projects", "companies", "people", "tags"];
/** Directories rest as one row each until you open them. Projects stay open. */
export const DEFAULT_COLLAPSED_SECTIONS: readonly string[] = ["companies", "people", "tags"];

const SECTIONS_KEY = "resonant.sidebar.collapsed";
const PROJECTS_KEY = "resonant.projectCompanies.v2";
/** Before v2 every project rested open, and only the ones you closed were saved. */
const LEGACY_PROJECTS_KEY = "resonant.collapsedProjectCompanies.v1";

export function readStored(key: string): unknown {
  try {
    return JSON.parse(localStorage.getItem(key) ?? "null");
  } catch {
    return null;
  }
}

/** False when storage is off (private browsing): the choice then lasts for this session. */
export function writeStored(key: string, value: unknown): boolean {
  try {
    localStorage.setItem(key, JSON.stringify(value));
    return true;
  } catch {
    return false;
  }
}

export const stringsIn = (value: unknown): string[] =>
  Array.isArray(value) ? value.filter((v): v is string => typeof v === "string") : [];

/** Your saved sections, or the resting default when you never chose. */
export function initialCollapsedSections(): Set<string> {
  const saved = readStored(SECTIONS_KEY);
  return new Set(Array.isArray(saved) ? stringsIn(saved) : DEFAULT_COLLAPSED_SECTIONS);
}

/** `persist` also hands your choice to the app, which keeps it across reinstalls. */
export function useCollapsedSections(persist: (list: string[]) => void) {
  const [collapsedSections, setCollapsedSections] = useState(initialCollapsedSections);

  const save = (list: string[]) => {
    setCollapsedSections(new Set(list));
    writeStored(SECTIONS_KEY, list);
    persist(list);
  };

  return {
    collapsedSections,
    /** The app's saved list wins; an empty one means it has none, so yours or the default stands. */
    adoptSavedSections: useCallback((list: string[] | undefined) => {
      if (list?.length) setCollapsedSections(new Set(list));
    }, []),
    toggleSectionCollapse: (id: string) =>
      save(collapsedSections.has(id) ? [...collapsedSections].filter((s) => s !== id) : [...collapsedSections, id]),
    setAllSectionsCollapsed: (collapsed: boolean) => save(collapsed ? ALL_SECTIONS : []),
  };
}

type ProjectChoices = Readonly<Record<string, boolean>>;

/** A project shows its companies while it, or one of them, is open. A choice you made wins. */
export function isProjectExpanded(id: string, openId: string | null, choices: ProjectChoices): boolean {
  return choices[id] ?? id === openId;
}

/** Set a project open or closed. Matching the resting state forgets the choice, so it follows you again. */
export function chooseProject(id: string, expanded: boolean, openId: string | null, choices: ProjectChoices): ProjectChoices {
  const others = Object.entries(choices).filter(([key]) => key !== id);
  return Object.fromEntries(expanded === (id === openId) ? others : [...others, [id, expanded]]);
}

export function initialProjectChoices(): ProjectChoices {
  const saved = readStored(PROJECTS_KEY);
  if (saved && typeof saved === "object") {
    return Object.fromEntries(Object.entries(saved).filter((e): e is [string, boolean] => typeof e[1] === "boolean"));
  }
  return Object.fromEntries(stringsIn(readStored(LEGACY_PROJECTS_KEY)).map((id) => [id, false]));
}

/** `openId`: the project you are in, directly or through one of its companies. */
export function useProjectDisclosure(folders: readonly { id: string }[], openId: string | null) {
  const [choices, setChoices] = useState(initialProjectChoices);

  const collapsedProjectFolders = useMemo(
    () => new Set(folders.filter((f) => !isProjectExpanded(f.id, openId, choices)).map((f) => f.id)),
    [folders, openId, choices],
  );
  const setProjectExpanded = useCallback((id: string, expanded: boolean) => {
    setChoices((prev) => {
      const next = chooseProject(id, expanded, openId, prev);
      writeStored(PROJECTS_KEY, next);
      return next;
    });
  }, [openId]);

  return { collapsedProjectFolders, setProjectExpanded };
}
