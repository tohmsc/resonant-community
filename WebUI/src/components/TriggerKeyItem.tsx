import { useEffect, useState } from "react";
import { Menu } from "@base-ui/react/menu";
import { call } from "../bridge";
import { Icons } from "./Icons";
import { Keys } from "./Keys";

// Top row of the name menu: the dictation key at a glance ("Dictate  fn  Hold").
// Opens Settings › Dictation. Reads settings each time the menu opens, so a
// key changed elsewhere shows up without a reload.

let cached: { key: string; mode: string } | null = null;

/** "fn (Globe)" → "fn": the cap shows the key, not its description. */
const shortKey = (label: string) => label.replace(/\s*\(.*\)\s*$/, "").trim() || label;

/** The user's dictation key and mode. Fetches on mount and whenever the window
 *  regains focus, so a key changed in Settings shows up without a reload. */
export function useTriggerKey() {
  const [info, setInfo] = useState(cached);
  useEffect(() => {
    let live = true;
    const refresh = () =>
      call("settings.full")
        .then((s) => {
          cached = { key: shortKey(s.hotkeyTriggerLabel?.trim() || s.hotkeyTrigger || "fn"), mode: s.hotkeyMode === "toggle" ? "Toggle" : "Hold" };
          if (live) setInfo(cached);
        })
        .catch(() => {});
    refresh();
    window.addEventListener("focus", refresh);
    return () => { live = false; window.removeEventListener("focus", refresh); };
  }, []);
  return info;
}

export function TriggerKeyItem({ onOpen }: { onOpen: () => void }) {
  const info = useTriggerKey();

  return (
    <Menu.Item className="mi mi-key" onClick={onOpen} aria-label={info ? `Dictate: ${info.mode.toLowerCase()} ${info.key}. Open dictation settings` : "Dictation settings"}>
      <Icons.dictation />Dictate
      <span className="mi-key-r" aria-hidden="true">
        {info && <><Keys size="inline" keys={[info.key]} /><small>{info.mode}</small></>}
      </span>
    </Menu.Item>
  );
}
