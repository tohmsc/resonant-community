// One tooltip for the whole UI. Any element with `data-tip` or a native `title`
// gets it, shown instantly (no hover delay) and placed by one rule:
//   1. to the right of the element, vertically centred;
//   2. if that doesn't fit, underneath it, centred;
//   3. if neither fits, at the bottom-right of the pointer (and it follows the pointer).
// Native `title` is lifted off the element while hovered so the OS tooltip never
// shows alongside ours, then put back on leave so React's DOM stays as it rendered it.

const GAP = 6; // between element and tip
const EDGE = 8; // keep-out from the viewport edge
const CURSOR_X = 12; // tip offset from the pointer hotspot (clears the arrow cursor)
const CURSOR_Y = 18;

let tip: HTMLDivElement | null = null;
let target: HTMLElement | null = null;
let liftedTitle: string | null = null; // the title we took off `target`, to restore
let pointer: { x: number; y: number } | null = null;
let followPointer = false;
let suppressed = false; // hidden by a click; re-shows only if the text changes
let observer: MutationObserver | null = null;

function tipText(el: HTMLElement): string {
  return (el.dataset.tip ?? el.getAttribute("title") ?? liftedTitleFor(el) ?? "").trim();
}
function liftedTitleFor(el: HTMLElement) {
  return el === target ? liftedTitle : null;
}

function findTarget(node: EventTarget | null): HTMLElement | null {
  const el = (node as Element | null)?.closest?.("[data-tip], [title]") as HTMLElement | null;
  if (!el || el.tagName === "IFRAME" || el instanceof SVGElement) return null;
  return el;
}

function ensureTip(): HTMLDivElement {
  if (tip) return tip;
  tip = document.createElement("div");
  tip.className = "tip tip-float";
  tip.setAttribute("role", "tooltip");
  tip.setAttribute("aria-hidden", "true"); // triggers carry their own aria-label
  tip.hidden = true;
  document.body.appendChild(tip);
  return tip;
}

const clamp = (v: number, lo: number, hi: number) => Math.max(lo, Math.min(v, Math.max(lo, hi)));

function place() {
  if (!tip || !target || tip.hidden) return;
  const r = target.getBoundingClientRect();
  const w = tip.offsetWidth;
  const h = tip.offsetHeight;
  const vw = document.documentElement.clientWidth;
  const vh = document.documentElement.clientHeight;
  let x: number;
  let y: number;
  let side: "right" | "bottom" | "cursor";

  if (r.right + GAP + w <= vw - EDGE) {
    side = "right";
    x = r.right + GAP;
    y = clamp(r.top + r.height / 2 - h / 2, EDGE, vh - EDGE - h);
  } else if (r.bottom + GAP + h <= vh - EDGE) {
    side = "bottom";
    x = clamp(r.left + r.width / 2 - w / 2, EDGE, vw - EDGE - w);
    y = r.bottom + GAP;
  } else {
    side = "cursor";
    // Keyboard focus has no pointer: sit above the element instead.
    const p = pointer ?? { x: r.left, y: r.top - GAP - h - CURSOR_Y };
    x = clamp(p.x + CURSOR_X, EDGE, vw - EDGE - w);
    y = p.y + CURSOR_Y + h <= vh - EDGE ? p.y + CURSOR_Y : p.y - GAP - h;
    y = clamp(y, EDGE, vh - EDGE - h);
  }
  followPointer = side === "cursor" && pointer !== null;
  tip.dataset.side = side;
  tip.style.transform = `translate3d(${Math.round(x)}px, ${Math.round(y)}px, 0)`;
}

function render() {
  if (!target) return;
  const text = tipText(target);
  const t = ensureTip();
  if (!text || suppressed) { t.hidden = true; return; }
  t.textContent = text;
  t.hidden = false;
  place();
}

function liftTitle(el: HTMLElement) {
  const title = el.getAttribute("title");
  if (title === null) return;
  liftedTitle = title;
  el.removeAttribute("title");
}

function show(el: HTMLElement, fromPointer: boolean) {
  if (el === target) { if (fromPointer) liftTitle(el); return; }
  hide();
  target = el;
  if (fromPointer) liftTitle(el);
  // Text can change while shown (e.g. "Copy" → "Copied"): follow it live.
  observer = new MutationObserver(() => {
    if (!target) return;
    if (target.hasAttribute("title")) liftTitle(target);
    suppressed = false;
    render();
  });
  observer.observe(el, { attributes: true, attributeFilter: ["title", "data-tip", "data-tip-seq"] });
  render();
}

function hide() {
  observer?.disconnect();
  observer = null;
  if (target && liftedTitle !== null && !target.hasAttribute("title")) target.setAttribute("title", liftedTitle);
  target = null;
  liftedTitle = null;
  suppressed = false;
  followPointer = false;
  if (tip) tip.hidden = true;
}

export function installTips() {
  document.addEventListener("pointerover", (e) => {
    if (e.pointerType === "touch") return;
    pointer = { x: e.clientX, y: e.clientY };
    const el = findTarget(e.target);
    if (el) show(el, true);
    else if (target && !target.contains(e.target as Node)) hide();
  });
  document.addEventListener("pointermove", (e) => {
    if (e.pointerType === "touch") return;
    pointer = { x: e.clientX, y: e.clientY };
    if (target && !target.isConnected) hide(); // its row was removed under the pointer
    else if (followPointer) place();
  }, { passive: true });
  document.addEventListener("pointerout", (e) => {
    if (target && !target.contains(e.relatedTarget as Node | null)) hide();
  });
  document.addEventListener("pointerdown", () => {
    if (!target || !tip) return;
    suppressed = true;
    tip.hidden = true;
  }, true);
  document.addEventListener("focusin", (e) => {
    const el = findTarget(e.target);
    if (!el || el !== e.target || !(e.target as HTMLElement).matches(":focus-visible")) return;
    pointer = null;
    show(el, false);
  });
  document.addEventListener("focusout", (e) => { if (target && e.target === target) hide(); });
  document.addEventListener("keydown", (e) => { if (e.key === "Escape" && target && tip && !tip.hidden) tip.hidden = true; });
  addEventListener("scroll", () => hide(), { capture: true, passive: true });
  addEventListener("blur", () => hide());
  addEventListener("resize", () => place());
}
