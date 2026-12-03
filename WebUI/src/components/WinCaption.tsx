import { useEffect, useRef, useState } from "react";
import { isWindowsPlatform, reportWinMaxRect, winChrome } from "../platform";

// Windows 11 caption buttons (minimize, maximize/restore, close), drawn at the
// right end of the top bar when the WebView2 host frames the window itself.
// The host toggles `html.win-maximized`; we follow it for the middle glyph.
// Glyphs are 10px, 1px strokes, matching Segoe Fluent's caption icons.

function useMaximized() {
  const read = () => document.documentElement.classList.contains("win-maximized");
  const [max, setMax] = useState(read);
  useEffect(() => {
    const mo = new MutationObserver(() => setMax(read()));
    mo.observe(document.documentElement, { attributes: true, attributeFilter: ["class"] });
    return () => mo.disconnect();
  }, []);
  return max;
}

export function WinCaption({ floating = false, maximizable = true }: { floating?: boolean; maximizable?: boolean }) {
  const win = isWindowsPlatform();
  const maximized = useMaximized();
  const maxBtnRef = useRef<HTMLButtonElement | null>(null);

  useEffect(() => {
    if (!win || !maximizable) return;
    const send = () => {
      const el = maxBtnRef.current;
      if (!el) return;
      const r = el.getBoundingClientRect();
      reportWinMaxRect({ x: r.left, y: r.top, width: r.width, height: r.height });
    };
    send();
    const ro = typeof ResizeObserver !== "undefined" && maxBtnRef.current
      ? new ResizeObserver(send)
      : null;
    if (ro && maxBtnRef.current) ro.observe(maxBtnRef.current);
    window.addEventListener("resize", send);
    return () => {
      ro?.disconnect();
      window.removeEventListener("resize", send);
      reportWinMaxRect(null);
    };
  }, [win, maximizable]);

  if (!win) return null;
  return (
    <div className={"win-caption" + (floating ? " floating" : "")} role="group" aria-label="Window controls">
      <button type="button" className="wc-btn" aria-label="Minimize" data-tip="Minimize" onClick={() => winChrome("minimize")}>
        <svg viewBox="0 0 10 10" width="10" height="10" aria-hidden="true"><path d="M0 5.5h10" stroke="currentColor" strokeWidth="1" /></svg>
      </button>
      {maximizable && (
        <button
          ref={maxBtnRef}
          type="button"
          className="wc-btn"
          aria-label={maximized ? "Restore" : "Maximize"}
          data-tip={maximized ? "Restore Down" : "Maximize"}
          onClick={() => winChrome("maximize")}
        >
          {maximized ? (
            <svg viewBox="0 0 10 10" width="10" height="10" fill="none" stroke="currentColor" strokeWidth="1" aria-hidden="true">
              <rect x="0.5" y="2.5" width="7" height="7" rx="1" />
              <path d="M2.5 2.5V1.5a1 1 0 0 1 1-1h5a1 1 0 0 1 1 1v5a1 1 0 0 1-1 1h-1" />
            </svg>
          ) : (
            <svg viewBox="0 0 10 10" width="10" height="10" fill="none" stroke="currentColor" strokeWidth="1" aria-hidden="true">
              <rect x="0.5" y="0.5" width="9" height="9" rx="1.2" />
            </svg>
          )}
        </button>
      )}
      <button type="button" className="wc-btn wc-close" aria-label="Close" data-tip="Close" onClick={() => winChrome("close")}>
        <svg viewBox="0 0 10 10" width="10" height="10" aria-hidden="true"><path d="M0.5 0.5l9 9M9.5 0.5l-9 9" stroke="currentColor" strokeWidth="1" /></svg>
      </button>
    </div>
  );
}
