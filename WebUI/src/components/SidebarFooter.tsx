import type { ReactNode } from "react";
import { Menu } from "@base-ui/react/menu";
import { call, type AppUpdateState } from "../bridge";
import { thisDevice } from "../platform";
import { Icons } from "./Icons";
import { TriggerKeyItem } from "./TriggerKeyItem";

/** One icon at the end of the footer row; its name shows as a tooltip. */
function SideTool({ label, current, onClick, children }: { label: string; current: boolean; onClick: () => void; children: ReactNode }) {
  return (
    <button type="button" className="side-tool" aria-label={label} data-tip={label} aria-current={current ? "page" : undefined} onClick={onClick}>
      {children}
    </button>
  );
}

function updateLabel(update: AppUpdateState): string {
  if (update.canRelaunch) return "Update ready";
  if (update.phase === "downloading") return "Downloading update…";
  return `Update ${update.displayVersion ?? ""}`.trim();
}

export function SidebarUpdateStrip({ update, onView }: { update: AppUpdateState | null; onView: () => void }) {
  if (!update?.available) return null;
  return (
    <div className="side-upd" role="status">
      <span className="side-upd-txt">{updateLabel(update)}</span>
      {update.canRelaunch
        ? <button type="button" className="btn p sm" onClick={() => void call("app.relaunchForUpdate")}>Restart</button>
        : <button type="button" className="btn g sm" onClick={onView}>View</button>}
    </div>
  );
}

/** You on the left, Insights and Settings on the right. Everything else is in your menu. */
export function SidebarFooter({ firstName, view, onInsights, onSettings, onVault, onImport, onSettingsPage, onError }: {
  firstName: string | null | undefined;
  view: string;
  onInsights: () => void;
  onSettings: () => void;
  onVault: () => void;
  onImport: () => void;
  onSettingsPage: (page: "general" | "dictation", anchor?: string) => void;
  onError: (message: string) => void;
}) {
  const name = firstName ?? "Resonant";
  const exportDiagnostics = () => {
    call("app.exportDiagnostics").catch((e: unknown) => onError(e instanceof Error ? e.message : String(e)));
  };
  return (
    <div className="side-foot">
      <Menu.Root>
        <Menu.Trigger className="who" aria-label={`${name}, account menu`}>
          <span className="av" aria-hidden="true">{name.slice(0, 1).toUpperCase()}</span>
          <span className="who-t">{name}</span>
        </Menu.Trigger>
        <Menu.Portal>
          <Menu.Positioner side="top" align="start" sideOffset={6}>
            <Menu.Popup className="menu">
              <div className="who-h"><b>{name}</b><small>On {thisDevice()}</small></div>
              <div className="msep" />
              <TriggerKeyItem onOpen={() => onSettingsPage("dictation")} />
              <div className="msep" />
              <Menu.Item className="mi" onClick={onVault}><Icons.vault />Vault</Menu.Item>
              <Menu.Item className="mi" onClick={() => void call("vault.reveal")}><Icons.folder />Reveal Local Vault</Menu.Item>
              <Menu.Item className="mi" onClick={onImport}><Icons.download />Import from…</Menu.Item>
              <div className="msep" />
              <Menu.Item className="mi" onClick={() => onSettingsPage("general")}><Icons.gear />Settings…</Menu.Item>
              <Menu.Item className="mi" onClick={() => onSettingsPage("general", "sec-help")}><Icons.support />Support &amp; Backup</Menu.Item>
              <Menu.Item className="mi" onClick={() => void call("app.openCommunity")}><Icons.discord />Discord community</Menu.Item>
              <div className="msep" />
              <Menu.Item className="mi" onClick={exportDiagnostics}>Export diagnostic report</Menu.Item>
            </Menu.Popup>
          </Menu.Positioner>
        </Menu.Portal>
      </Menu.Root>
      <div className="side-tools" role="toolbar" aria-label="Insights and Settings">
        <SideTool label="Insights" current={view === "insights"} onClick={onInsights}><Icons.insights /></SideTool>
        <SideTool label="Settings" current={view === "settings"} onClick={onSettings}><Icons.gear /></SideTool>
      </div>
    </div>
  );
}
