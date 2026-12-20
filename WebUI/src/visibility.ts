import { useEffect, useState } from "react";

export function isSurfaceVisible(): boolean {
  if (typeof document === "undefined") return true;
  return !document.documentElement.hasAttribute("data-surface-hidden") && !document.hidden;
}

function readVisibleDetail(e: Event): boolean | null {
  if (!(e instanceof CustomEvent)) return null;
  const detail: unknown = e.detail;
  if (typeof detail === "object" && detail !== null && "visible" in detail) {
    const record: { visible?: unknown } = detail;
    return typeof record.visible === "boolean" ? record.visible : null;
  }
  return null;
}

export function useSurfaceVisible(): boolean {
  const [visible, setVisible] = useState(isSurfaceVisible);
  useEffect(() => {
    const sync = () => setVisible(isSurfaceVisible());
    const onSurfaceVisibility = (e: Event) => {
      const next = readVisibleDetail(e);
      if (next !== null) {
        setVisible(next && !document.hidden);
      } else {
        sync();
      }
    };
    window.addEventListener("resonant:visibility", onSurfaceVisibility);
    document.addEventListener("visibilitychange", sync);
    sync();
    return () => {
      window.removeEventListener("resonant:visibility", onSurfaceVisibility);
      document.removeEventListener("visibilitychange", sync);
    };
  }, []);
  return visible;
}
