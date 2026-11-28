# Resonant web UI

The new main window: React 19 + [Base UI](https://base-ui.com), monochrome (Geist, pure greys).
Swift hosts it in a WKWebView (`Sources/Resonant/UI/WebMain/WebMainWindowController.swift`).

```sh
npm install
npm run dev        # http://localhost:5178/ (app, mock data) and /canvas.html (design canvas)
npm run typecheck  # app and tests
npm run build      # writes ../Sources/Resonant/WebUIBundle/index.html (one self-contained file, committed)
npm test           # vitest: bridge unit tests and the Swift ⇄ TypeScript contract
```

Try it in the app (opt-in while it reaches parity):

```sh
defaults write <defaults suite> webMainWindowEnabled -bool YES   # or launch with --web-ui
RESONANT_WEBUI_DEV_URL=http://localhost:5178 swift run Resonant --web-ui   # live-reload against vite
```

Bridge: `src/bridge.ts` ⇄ `WebUIBridge` (Swift, `Sources/Resonant/UI/WebMain/WebUIBridge*.swift`).
Requests use `postMessage` with a reply; Swift pushes events (`feed.changed`, `meeting.changed`, …)
through `window.__resonantPush`. Screens the web UI doesn't have yet open the SwiftUI window
(`app.openLegacy`).

- `BRIDGE_METHODS` / `PUSH_EVENTS` in `bridge.ts` list every method and event. `tsc` checks them against
  the `Methods` and `PushEvent` types; `src/__tests__/contract.test.ts` checks them against Swift's
  `WebUIBridge.RPCMethod` and its `push("…")` calls. Add a method in all three places.
- Mock data lives in `src/mockBridge.ts` and loads only in dev (`import.meta.env.DEV`). Outside the app,
  a production build throws "Resonant native bridge unavailable"; the contract test checks no fixture
  reaches `index.html`.
