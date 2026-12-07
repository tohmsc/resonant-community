import { defineConfig, type Plugin } from "vite";
import react from "@vitejs/plugin-react";
import { viteSingleFile } from "vite-plugin-singlefile";
import { createReadStream, existsSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const bundleDir = fileURLToPath(new URL("../Sources/Resonant/WebUIBundle", import.meta.url));

// The indicator clips (GIFs and posters filmed by scripts/indicator_clips)
// live next to the built index.html in WebUIBundle/indicators/ and are loaded
// as `./indicators/<clip>.<theme>.gif`, never inlined. The dev server has no
// copy of them, so serve that folder at /indicators/ while developing.
function serveIndicatorClips(): Plugin {
  const dir = join(bundleDir, "indicators");
  return {
    name: "resonant-indicator-clips",
    apply: "serve",
    configureServer(server) {
      server.middlewares.use("/indicators", (req, res, next) => {
        const name = decodeURIComponent((req.url ?? "/").split("?")[0]).replace(/^\/+/, "");
        if (!/^[\w-]+\.(?:dark|light)\.(?:gif|png)$/.test(name)) return next();
        const file = join(dir, name);
        if (!existsSync(file)) return next();
        res.setHeader("Content-Type", name.endsWith(".gif") ? "image/gif" : "image/png");
        res.setHeader("Cache-Control", "no-cache");
        createReadStream(file).pipe(res);
      });
    },
  };
}

// The app build is one self-contained index.html (scripts, styles and fonts
// inlined) so the Swift app can load it from its resource bundle over file://
// without a server. The canvas (canvas.html) is a dev-only design surface.
export default defineConfig({
  plugins: [react(), viteSingleFile(), serveIndicatorClips()],
  base: "./",
  build: {
    outDir: bundleDir,
    // Keep the previous single-file index.html in place until Vite writes the
    // new one, instead of wiping the directory upfront. It must never empty
    // it: indicators/ (the filmed clips) lives there too.
    emptyOutDir: false,
    assetsInlineLimit: 100_000_000,
    rollupOptions: { input: fileURLToPath(new URL("./index.html", import.meta.url)) },
  },
  server: { port: 5178, strictPort: true },
});
