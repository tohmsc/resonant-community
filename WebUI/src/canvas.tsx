import { StrictMode, useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import { createRoot } from "react-dom/client";
import "@fontsource-variable/geist";
import "@fontsource-variable/geist-mono";
import "./canvas.css";
import { Mark } from "./components/Mark";

// Design canvas: every frame is the real app (index.html) in an iframe, so
// what you see here is exactly what ships. Frames use the mock bridge.

interface Frame { id: string; label: string; tag: string; w: number; h: number; q: string }
const SECTIONS: { title: string; sub: string; frames: Frame[] }[] = [
  {
    title: "Mac app", sub: "The live React + Base UI build. Resize behaviour is real: one 860px column; status lives in the top strip.",
    frames: [
      { id: "home-light", label: "Home", tag: "light · 1200", w: 1200, h: 760, q: "theme=light" },
      { id: "dictating-light", label: "Dictating", tag: "light · 1200", w: 1200, h: 760, q: "theme=light&dictating" },
      { id: "home-dark", label: "Home", tag: "dark · 1200", w: 1200, h: 760, q: "theme=dark" },
    ],
  },
  {
    title: "", sub: "",
    frames: [
      { id: "settings", label: "Quick settings", tag: "light", w: 1200, h: 760, q: "theme=light&settings" },
      { id: "narrow", label: "Narrow window", tag: "dark · 820", w: 820, h: 760, q: "theme=dark" },
      { id: "phone", label: "Compact", tag: "light · 390", w: 390, h: 760, q: "theme=light" },
    ],
  },
  {
    title: "Meeting controller", sub: "Top centre of the window. One line for the meeting situation; click it for today.",
    frames: [
      { id: "mc-soon", label: "Starting soon", tag: "light", w: 1200, h: 520, q: "theme=light" },
      { id: "mc-rec", label: "Recording", tag: "dark", w: 1200, h: 520, q: "theme=dark&live=recording" },
      { id: "mc-open", label: "Today", tag: "light", w: 1200, h: 520, q: "theme=light&meetings=open" },
      { id: "dictating", label: "Dictating", tag: "dark", w: 1200, h: 520, q: "theme=dark&dictating" },
    ],
  },
  {
    title: "Meeting panel", sub: "Opens on its own when a meeting starts or records; close it and it stays closed for that meeting. The floating companion is hidden from screen sharing.",
    frames: [
      { id: "mp-rec", label: "Side panel · recording", tag: "light", w: 1200, h: 760, q: "theme=light&live=recording" },
      { id: "mp-proc", label: "Side panel · writing up", tag: "dark", w: 1200, h: 760, q: "theme=dark&live=processing" },
      { id: "dock", label: "Edge tab", tag: "light", w: 54, h: 60, q: "theme=light&view=companion&mode=dock&live=recording" },
      { id: "dock-open", label: "Edge tab · hover", tag: "dark", w: 422, h: 60, q: "theme=dark&view=companion&mode=dock-open&live=recording" },
      { id: "detect", label: "Meeting detected", tag: "light", w: 372, h: 112, q: "theme=light&view=companion&mode=detect&live=detecting" },
      { id: "float-panel", label: "Floating panel", tag: "dark", w: 392, h: 760, q: "theme=dark&view=companion&mode=panel&live=recording" },
    ],
  },
  {
    title: "Logos", sub: "Every app, site and meeting tool Resonant can name. In the app, installed apps show their own icon.",
    frames: [
      { id: "logos-light", label: "Logo set", tag: "light", w: 1200, h: 1180, q: "theme=light&logos" },
      { id: "logos-dark", label: "Logo set", tag: "dark", w: 1200, h: 1180, q: "theme=dark&logos" },
    ],
  },
];

function Canvas() {
  const cv = useRef<HTMLDivElement>(null);
  const world = useRef<HTMLDivElement>(null);
  const [v, setV] = useState({ x: 0, y: 0, k: 0.3 });
  const drag = useRef<{ x: number; y: number; v: typeof v } | null>(null);

  const fit = useCallback((el: HTMLElement | null, pad = 64) => {
    const w0 = world.current!;
    const k0 = v.k;
    const wr = w0.getBoundingClientRect();
    let x0 = 0, y0 = 0, w = w0.scrollWidth, h = w0.scrollHeight;
    if (el) { const r = el.getBoundingClientRect(); x0 = (r.left - wr.left) / k0; y0 = (r.top - wr.top) / k0; w = r.width / k0; h = r.height / k0; }
    const W = innerWidth, H = innerHeight - 60;
    const k = Math.min((W - pad * 2) / w, (H - pad * 2) / h, 2);
    setV({ k, x: (W - w * k) / 2 - x0 * k, y: (H - h * k) / 2 - y0 * k });
  }, [v.k]);

  useLayoutEffect(() => {
    const f = new URLSearchParams(location.search).get("focus");
    setTimeout(() => fit(f ? document.getElementById("f-" + f) : null), 50);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  useEffect(() => {
    const el = cv.current!;
    const wheel = (e: WheelEvent) => {
      e.preventDefault();
      setV((p) => {
        if (e.ctrlKey || e.metaKey) {
          const k = Math.min(3, Math.max(0.05, p.k * Math.exp(-e.deltaY * 0.01)));
          return { k, x: e.clientX - (e.clientX - p.x) * (k / p.k), y: e.clientY - (e.clientY - p.y) * (k / p.k) };
        }
        return { ...p, x: p.x - e.deltaX, y: p.y - e.deltaY };
      });
    };
    el.addEventListener("wheel", wheel, { passive: false });
    const key = (e: KeyboardEvent) => { if (e.key === "0") fit(null); };
    addEventListener("keydown", key);
    return () => { el.removeEventListener("wheel", wheel); removeEventListener("keydown", key); };
  }, [fit]);

  const zoom = (f: number) => setV((p) => {
    const k = Math.min(3, Math.max(0.05, p.k * f)), cx = innerWidth / 2, cy = innerHeight / 2;
    return { k, x: cx - (cx - p.x) * (k / p.k), y: cy - (cy - p.y) * (k / p.k) };
  });

  return (
    <>
      <div className="brand"><Mark size={18} />Resonant <small>· canvas · live build</small></div>
      <div ref={cv} className="cv"
        onPointerDown={(e) => { drag.current = { x: e.clientX, y: e.clientY, v }; cv.current!.setPointerCapture(e.pointerId); }}
        onPointerMove={(e) => { const d = drag.current; if (d) setV({ ...d.v, x: d.v.x + e.clientX - d.x, y: d.v.y + e.clientY - d.y }); }}
        onPointerUp={() => { drag.current = null; }}>
        <div ref={world} className="world" style={{ transform: `translate(${v.x}px, ${v.y}px) scale(${v.k})` }}>
          {SECTIONS.map((s, i) => (
            <section key={i}>
              {s.title && <><h2 className="section-title">{s.title}</h2><p className="section-sub">{s.sub}</p></>}
              <div className="frames">
                {s.frames.map((f) => (
                  <div key={f.id} id={"f-" + f.id}>
                    <div className="frame-label"><b>{f.label}</b><span>{f.tag}</span><code>{f.id}</code></div>
                    <div className="frame-box" style={{ width: f.w, height: f.h }}>
                      <iframe title={f.label} src={`./index.html?${f.q}`} width={f.w} height={f.h} />
                    </div>
                  </div>
                ))}
              </div>
            </section>
          ))}
        </div>
      </div>
      <div className="bar">
        {SECTIONS.flatMap((s) => s.frames).map((f) => (
          <button key={f.id} onClick={() => fit(document.getElementById("f-" + f.id))}>{f.label}{f.tag.includes("dark") ? " ◐" : ""}</button>
        ))}
        <span className="sep" />
        <button onClick={() => zoom(0.8)} aria-label="Zoom out">−</button>
        <span className="z">{Math.round(v.k * 100)}%</span>
        <button onClick={() => zoom(1.25)} aria-label="Zoom in">+</button>
        <button onClick={() => fit(null)}>Fit</button>
      </div>
    </>
  );
}

createRoot(document.getElementById("root")!).render(<StrictMode><Canvas /></StrictMode>);
