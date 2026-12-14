const ACTION_HEADING_TITLES = new Set([
  "action items",
  "action item",
  "next steps",
  "next step",
  "follow-ups",
  "follow ups",
  "follow-up",
  "follow up",
  "immediate actions",
  "deal next steps",
  "hiring next steps",
  "experiments & owners",
  "to-do",
  "to-dos",
  "todo",
  "todos",
  "tasks",
  "commitments",
  "deliverables",
]);

const PLACEHOLDER_BODY_LINES = new Set([
  "none",
  "none captured",
  "none noted",
  "none stated",
  "none identified",
  "none detected",
  "none recorded",
  "none mentioned",
  "n/a",
  "na",
  "tbd",
  "nothing committed",
  "nothing to do",
  "no action items",
  "no concrete action items detected",
]);

const HEADING_RE = /^#{1,4}[ \t]+(.+)$/;
const CHECKBOX_RE = /^[ \t]*[-*+][ \t]+\[[ xX]\][ \t]+\S/;
const PLAIN_BULLET_RE = /^[ \t]*(?:[-*+•][ \t]+|\d+[.)][ \t]+)\S/;

function normalizeHeadingTitle(headingLine: string): string {
  return headingLine
    .replace(/^#{1,4}[ \t]+/, "")
    .replaceAll("*", "")
    .replaceAll("_", "")
    .replaceAll("`", "")
    .replace(/:+$/, "")
    .trim()
    .toLowerCase();
}

function isPlaceholderLine(line: string): boolean {
  const withoutBullet = line
    .trim()
    .replace(/^(?:[-*+•][ \t]+|\d+[.)][ \t]+)/, "")
    .replaceAll("*", "")
    .replaceAll("_", "")
    .replace(/[.!]+$/, "")
    .trim()
    .toLowerCase();
  if (!withoutBullet) return true;
  if (PLACEHOLDER_BODY_LINES.has(withoutBullet)) return true;
  return /^no\s+(?:action|concrete|follow|next|explicit|item|task|commitment|to-?do|deliverable)/.test(
    withoutBullet,
  );
}

interface MarkdownSection {
  heading: string | null;
  lines: string[];
}

function splitMarkdownSections(markdown: string): MarkdownSection[] {
  const sections: MarkdownSection[] = [];
  let current: MarkdownSection = { heading: null, lines: [] };
  for (const raw of markdown.split("\n")) {
    const trimmed = raw.trim();
    if (HEADING_RE.test(trimmed)) {
      if (current.heading !== null || current.lines.length > 0) {
        sections.push(current);
      }
      current = { heading: raw, lines: [] };
    } else {
      current.lines.push(raw);
    }
  }
  if (current.heading !== null || current.lines.length > 0) {
    sections.push(current);
  }
  return sections;
}

/**
 * Removes action-item sections and standalone checklist lines from enhanced notes
 * when `actionItems` are already rendered in the dedicated interactive list below,
 * preventing duplicate non-clickable checkboxes in MeetingDetail.
 */
export function stripDuplicateActionItemsSection(markdown: string): string {
  const trimmed = markdown.trim();
  if (!trimmed) return "";

  const sections = splitMarkdownSections(trimmed);
  const keptBlocks: string[] = [];

  for (const sec of sections) {
    const isActionHeading = sec.heading !== null && ACTION_HEADING_TITLES.has(normalizeHeadingTitle(sec.heading));
    const nonEmptyBody = sec.lines.filter((l) => l.trim().length > 0);
    const allCheckboxOrPlaceholder =
      nonEmptyBody.length > 0 &&
      nonEmptyBody.every((l) => CHECKBOX_RE.test(l) || isPlaceholderLine(l));

    const filteredLines = sec.lines.filter((raw) => {
      const t = raw.trim();
      if (!t) return true;
      if (CHECKBOX_RE.test(raw)) return false;
      if (isActionHeading || allCheckboxOrPlaceholder) {
        if (isPlaceholderLine(t)) return false;
        if (PLAIN_BULLET_RE.test(raw)) return false;
      }
      return true;
    });

    const hasRemainingContent = filteredLines.some((l) => l.trim().length > 0);
    if (!hasRemainingContent) {
      continue;
    }

    const body = filteredLines.join("\n").trim();
    if (sec.heading !== null) {
      keptBlocks.push(`${sec.heading.trimEnd()}\n\n${body}`);
    } else {
      keptBlocks.push(body);
    }
  }

  return keptBlocks.join("\n\n").trim();
}

/** Formats an action item due date without redundant `"due By ..."` prefixes. */
export function formatActionDue(due: string | null | undefined): string | null {
  if (!due) return null;
  const clean = due
    .trim()
    .replace(/^(?:due|by|before|until|on)\s+/i, "")
    .trim();
  return clean ? `due ${clean}` : null;
}
