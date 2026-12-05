import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";
import { viteSingleFile } from "vite-plugin-singlefile";
import { fileURLToPath } from "node:url";

// The app build is one self-contained index.html (scripts, styles and fonts
// inlined) so the Swift app can load it from its resource bundle over file://
// without a server. The canvas (canvas.html) is a dev-only design surface.
export default defineConfig({
  plugins: [react(), viteSingleFile()],
  base: "./",
  build: {
    outDir: fileURLToPath(new URL("../Sources/Resonant/WebUIBundle", import.meta.url)),
    // Keep the previous single-file index.html in place until Vite writes the
    // new one, instead of wiping the directory upfront.
    emptyOutDir: false,
    assetsInlineLimit: 100_000_000,
    rollupOptions: { input: fileURLToPath(new URL("./index.html", import.meta.url)) },
  },
  server: { port: 5178, strictPort: true },
});
