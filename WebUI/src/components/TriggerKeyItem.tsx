import { useEffect, useState } from "react";
import { Menu } from "@base-ui/react/menu";
import { call } from "../bridge";
import { Icons } from "./Icons";

// Top row of the name menu: the dictation key at a glance ("Dictate  fn  Hold").
// Opens Settings › Dictation. Reads settings each time the menu opens, so a
// key changed elsewhere shows up without a reload.

let cached: { key: string; mode: string } | null = null;

/** "fn (Globe)" → "fn": the cap shows the key, not its description. */
const shortKey = (label: string) => label.replace(/\s*\(.*\)\s*$/, "").trim() || label;

export function TriggerKeyItem({ onOpen }: { onOpen: () => void }) {
  const [info, setInfo] = useState(cached);
  useEffect(() => {
    let live = true;
    call("settings.full")
      .then((s) => {
        cached = { key: shortKey(s.hotkeyTriggerLabel?.trim() || s.hotkeyTrigger || "fn"), mode: s.hotkeyMode === "toggle" ? "Toggle" : "Hold" };
        if (live) setInfo(cached);
      })
      .catch(() => {});
    return () => { live = false; };
  }, []);

  return (
    <Menu.Item className="mi mi-key" onClick={onOpen} aria-label={info ? `Dictate: ${info.mode.toLowerCase()} ${info.key}. Open dictation settings` : "Dictation settings"}>
      <Icons.dictation />Dictate
      <span className="mi-key-r" aria-hidden="true">
        {info && <><span className="kbd">{info.key}</span><small>{info.mode}</small></>}
      </span>
    </Menu.Item>
  );
}
