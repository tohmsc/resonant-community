import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import "@fontsource-variable/geist";
import "@fontsource-variable/geist-mono";
import "./styles.css";
import { App } from "./App";
import { call, isNative } from "./bridge";
import { Logos } from "./screens/Logos";
import { MeetingsProvider } from "./meetings";
import { Companion } from "./screens/Companion";
import { SignIn } from "./screens/SignIn";

// ?theme=light|dark pins the appearance (canvas frames); the app otherwise follows macOS.
const theme = new URLSearchParams(location.search).get("theme");
if (theme === "light" || theme === "dark") document.documentElement.classList.add(`theme-${theme}`);

// Window chrome: the top strip moves the window and double-click zooms it,
// like a native titlebar. Controls inside the strip keep their clicks.
if (isNative) {
  const inDragRegion = (t: EventTarget | null) => {
    const el = t as HTMLElement | null;
    return !!el?.closest?.("[data-drag]") && !el.closest("button, input, a, [role='button'], [role='dialog'], .mc");
  };
  document.addEventListener("mousedown", (e) => { if (e.button === 0 && e.detail === 1 && inDragRegion(e.target)) call("window.drag"); });
  document.addEventListener("dblclick", (e) => { if (inDragRegion(e.target)) call("window.zoom"); });
}

const view = new URLSearchParams(location.search).get("view");
if (view === "companion") document.documentElement.classList.add("companion");

// In the browser preview, draw the traffic lights where macOS puts them
// (unified title bar: 12px circles centred at x 26/49/72, y 26) so layouts
// can be judged against them.
if (!isNative && view !== "companion" && view !== "auth" && !new URLSearchParams(location.search).has("logos")) {
  const lights = document.createElement("div");
  lights.className = "fake-lights";
  lights.setAttribute("aria-hidden", "true");
  lights.innerHTML = "<i></i><i></i><i></i>";
  document.body.appendChild(lights);
}

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    {view === "auth" ? <SignIn /> : view === "companion"
      ? <MeetingsProvider><Companion /></MeetingsProvider>
      : new URLSearchParams(location.search).has("logos") ? <Logos /> : <MeetingsProvider><App /></MeetingsProvider>}
  </StrictMode>,
);
