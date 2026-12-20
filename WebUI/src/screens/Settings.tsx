import type { FullSettings } from "../bridge";
import { hotkeyInfo } from "../hotkeys";
import { resolveSettingsRoute, COMMANDS_HIDDEN, type SettingsPage, type SettingsView } from "../settingsNav";
import { useFullSettings } from "./settings/useFullSettings";
import { DictationSettings } from "./settings/Dictation";
import { MeetingsSettings } from "./settings/Meetings";
import { GeneralSettings } from "./settings/General";
import { PrivacyScreen } from "./Privacy";
import "../screens.css";

// Settings › the pages built from FullSettings (Dictation, Meetings, Privacy,
// General). Each lives in ./settings/; this file routes to them and keeps the
// exports other screens and tests import from "./Settings".

export {
  DICTATION_INDICATOR_OPTIONS,
  dictationIndicatorOptions,
  resolvedIndicatorStyle,
  type DictationIndicatorOption,
} from "./DictationIndicatorPicker";

export {
  COMMANDS_HIDDEN,
  isSettingsPage,
  LEGACY_SETTINGS_ROUTES,
  resolveSettingsRoute,
  SETTINGS_PAGES,
  sidebarPageFor,
  type SettingsPage,
  type SettingsView,
} from "../settingsNav";

export { SettingsHead } from "../components/SettingsLayout";
export { showsSpacebarLockToggle } from "./settings/Dictation";

export interface ShortcutRowSpec {
  id: string;
  label: string;
  prefix?: string;
  keys: string[];
}

/** Shortcuts listed under Settings › Dictation › Shortcuts. Omits Voice Command while Commands is hidden, and omits Memo rows when Control is a primary or alternate trigger. */
export function dictationShortcutRows(
  s: Pick<FullSettings, "hotkeyTrigger" | "hotkeyTriggerLabel" | "hotkeyMode" | "hotkeyHoldLockEnabled" | "hotkeyDoubleTapLockEnabled" | "aiCommandsEnabled" | "commandShortcutEnabled" | "hotkeyShortcutsLegend" | "hotkeyAlternateTriggers"> | null,
  { commandsHidden = COMMANDS_HIDDEN }: { commandsHidden?: boolean } = {},
): ShortcutRowSpec[] {
  const triggerLabel = s?.hotkeyTriggerLabel?.trim() || "fn";
  const isHoldMode = (s?.hotkeyMode ?? "hold") === "hold";
  const triggerKeyName = s?.hotkeyTrigger === "fn" ? "fn" : triggerLabel;
  const { memoAvailable } = hotkeyInfo(s);
  return [
    ...(isHoldMode
      ? [
          { id: "dictate", label: "Dictate", prefix: "Hold", keys: [triggerKeyName] },
          ...(s?.hotkeyHoldLockEnabled !== false
            ? [{ id: "lock-space", label: "Hands-free", keys: [triggerKeyName, "Space"] }]
            : []),
          ...(s?.hotkeyDoubleTapLockEnabled === true
            ? [{ id: "lock-double-tap", label: "Hands-free", prefix: "Double-tap", keys: [triggerKeyName] }]
            : []),
        ]
      : [{ id: "dictate", label: "Dictate (hands-free)", prefix: "Tap", keys: [triggerKeyName] }]),
    ...(memoAvailable
      ? [
          { id: "memo", label: "Memo", keys: [triggerKeyName, "⌃ Control"] },
          ...(s?.hotkeyHoldLockEnabled !== false
            ? [{ id: "memo-lock", label: "Hands-free memo", keys: [triggerKeyName, "⌃ Control", "Space"] }]
            : []),
        ]
      : []),
    ...(!commandsHidden && s?.aiCommandsEnabled !== false && (s?.commandShortcutEnabled === true || s?.aiCommandsEnabled === true)
      ? [{ id: "command", label: "Voice command", keys: s?.hotkeyShortcutsLegend?.find((r) => r.id === "command")?.keys ?? [triggerKeyName, "⇧ Shift"] }]
      : []),
  ];
}

/** One Settings page built from FullSettings. Older page ids resolve through
 *  LEGACY_SETTINGS_ROUTES (e.g. "labs" and "account" open General). */
export function SettingsScreen({
  page,
  onBack,
  onOpenImport,
  onClearedWorkspace,
  onNavigate,
}: {
  page: SettingsPage | SettingsView;
  /** Switch Settings page (subviews, links between pages). */
  onNavigate?: (page: SettingsPage | SettingsView, anchor?: string | null) => void;
  /** Only when the sidebar is hidden, so there's still a visible way out. */
  onBack?: () => void;
  onOpenImport: () => void;
  onClearedWorkspace?: () => void;
}) {
  const view = resolveSettingsRoute(page).page;
  const nav = onNavigate ?? (() => {});
  if (view === "meetings") return <MeetingsSettings onBack={onBack} />;
  if (view === "privacy") return <PrivacySettings onBack={onBack} onClearedWorkspace={onClearedWorkspace ?? (() => {})} />;
  if (view === "general") return <GeneralSettings onBack={onBack} onOpenImport={onOpenImport} onNavigate={nav} />;
  return <DictationSettings onBack={onBack} onNavigate={nav} />;
}

function PrivacySettings({ onBack, onClearedWorkspace }: { onBack?: () => void; onClearedWorkspace: () => void }) {
  const { s, error, load, update } = useFullSettings();
  return <PrivacyScreen s={s} settingsError={error} onRetrySettings={() => void load(true)} onUpdate={update} onBack={onBack} onClearedWorkspace={onClearedWorkspace} />;
}
