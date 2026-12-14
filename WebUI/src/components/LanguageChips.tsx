import { useState } from "react";
import { languageLabel, normalizeLanguage } from "../modelRecommend";

// Language chips: every language a speech model understands, as a wrapping strip.
// Used in Settings › Dictation › Languages, the Speech Models catalog and setup
// rows, and model rows elsewhere. Styles: `.lang-chips` in screens.css.

function normalizedTargetCodes(targets: readonly string[]): string[] {
  return targets.map((t) => normalizeLanguage(t)).filter((t) => t !== "auto");
}

/** Unique, normalized language codes: the given targets first (in their order), then A–Z by label. */
export function sortLanguagesForDisplay(codes: readonly string[], targets: readonly string[] = []): string[] {
  const unique = Array.from(new Set(codes.map((c) => normalizeLanguage(c)).filter((c) => c !== "auto")));
  const normalizedTargets = normalizedTargetCodes(targets);
  const rank = (c: string) => {
    const i = normalizedTargets.indexOf(c);
    return i === -1 ? normalizedTargets.length : i;
  };
  return unique.sort((a, b) => rank(a) - rank(b) || languageLabel(a).localeCompare(languageLabel(b)));
}

/** A wrapping strip of language chips; the languages you dictate in come first, filled. */
export function LanguageChips({
  codes,
  targets = [],
  className,
  id,
  label,
}: {
  codes: readonly string[];
  /** The next dictation's language and the primed ones. */
  targets?: readonly string[];
  className?: string;
  id?: string;
  label?: string;
}) {
  const normalizedTargets = normalizedTargetCodes(targets);
  return (
    <ul className={"lang-chips" + (className ? ` ${className}` : "")} id={id} aria-label={label}>
      {sortLanguagesForDisplay(codes, normalizedTargets).map((c) => {
        const selected = normalizedTargets.includes(c);
        return (
          <li key={c} className={selected ? "on" : undefined}>
            {languageLabel(c)}
            {selected && <span className="sr-only"> (your dictation language)</span>}
          </li>
        );
      })}
    </ul>
  );
}

/** Open/closed state for a "25 languages ›" disclosure; only expandable with more than one language. */
export function useLanguagesDisclosure(languages: readonly string[] | null | undefined, detailId: string) {
  const [open, setOpen] = useState(false);
  const expandable = sortLanguagesForDisplay(languages ?? []).length > 1;
  return { open: open && expandable, expandable, detailId, toggle: () => setOpen((o) => !o) };
}
