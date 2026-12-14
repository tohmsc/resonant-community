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
import { Onboarding } from "./screens/Onboarding";
import { BillingScreen } from "./screens/Billing";
import { installTips } from "./tips";
import { isWindowsPlatform, winChrome } from "./platform";
import { WinCaption } from "./components/WinCaption";

installTips();

// ?theme=light|dark pins the appearance (canvas frames); the app otherwise follows the OS.
const theme = new URLSearchParams(location.search).get("theme");
if (theme === "light" || theme === "dark") document.documentElement.classList.add(`theme-${theme}`);

// Windows: the WebView2 host adds html.platform-win itself; ?platform=win
// previews that chrome (caption buttons, no traffic lights) in a browser, and
// a Windows user agent gets it too so the styles below key off one class.
const windows = isWindowsPlatform();
if (windows) document.documentElement.classList.add("platform-win");

const view = new URLSearchParams(location.search).get("view");
if (view === "companion") document.documentElement.classList.add("companion");

// Window chrome: the top strip moves the window and double-click zooms it,
// like a native titlebar. Controls inside the strip keep their clicks.
if (isNative) {
  const fixedWindow = view === "auth" || view === "onboarding" || view === "billing" || view === "companion";
  const inDragRegion = (t: EventTarget | null) => {
    const el = t as HTMLElement | null;
    return !!el?.closest?.("[data-drag]") && !el.closest("button, input, a, [role='button'], [role='dialog'], .mc, .win-caption");
  };
  document.addEventListener("mousedown", (e) => { if (e.button === 0 && e.detail === 1 && inDragRegion(e.target)) call("window.drag"); });
  document.addEventListener("dblclick", (e) => { if (!fixedWindow && inDragRegion(e.target)) call("window.zoom"); });
  if (windows) {
    document.addEventListener("keydown", (e) => {
      if (e.altKey && !e.ctrlKey && !e.metaKey && !e.shiftKey && (e.code === "Space" || e.key === " ")) {
        e.preventDefault();
        winChrome("sysmenu");
      }
    });
  }
}

// In the browser preview, draw the traffic lights where macOS puts them
// (unified title bar: 12px circles centred at x 26/49/72, y 26) so layouts
// can be judged against them.
if (!isNative && !windows && view !== "companion" && view !== "auth" && view !== "onboarding" && view !== "billing" && !new URLSearchParams(location.search).has("logos")) {
  const lights = document.createElement("div");
  lights.className = "fake-lights";
  lights.setAttribute("aria-hidden", "true");
  lights.innerHTML = "<i></i><i></i><i></i>";
  document.body.appendChild(lights);
}

// Windows frames these single-purpose windows itself too: give them caption
// buttons in the top-right corner. The main window draws its own in the titlebar.
const floatingCaption = windows && (view === "auth" || view === "onboarding" || view === "billing");

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    {floatingCaption && <WinCaption placement="floating" maximizable={false} />}
    {view === "auth" ? <SignIn />
      : view === "onboarding" ? <Onboarding />
      : view === "billing" ? <BillingScreen />
      : view === "companion" ? <MeetingsProvider><Companion /></MeetingsProvider>
      : new URLSearchParams(location.search).has("logos") ? <Logos /> : <MeetingsProvider><App /></MeetingsProvider>}
  </StrictMode>,
);
