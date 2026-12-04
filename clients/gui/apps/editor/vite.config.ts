import { fileURLToPath } from "node:url";
import { defineConfig } from "vite";

// The code editor the Files view frames (troupe #1351), built to three static files with
// fixed names: `index.html`, `editor.js` and `editor.css`. The plane's artifacts host serves
// them at `/editor/` and the desktop app's own build carries a copy under `editor/`.
//
// One classic script, not a module: the frame is sandboxed without `allow-same-origin`, so
// its origin is `null` and a module script, which the browser fetches in CORS mode, is
// another origin's even from its own host, which answers none readably. A classic script
// and a stylesheet are fetched without CORS. The fonts are inlined, for the same reason.
export default defineConfig({
  publicDir: "public",
  resolve: {
    alias: {
      // The bridge's method names and key matching, from the one file that defines them for
      // the host as well; that file imports nothing.
      "@troupe/client/views": fileURLToPath(new URL("../../packages/client/src/views.ts", import.meta.url)),
    },
  },
  define: { __TROUPE_VERSION__: JSON.stringify(process.env["npm_package_version"] ?? "dev") },
  build: {
    target: "es2022",
    outDir: "dist",
    emptyOutDir: true,
    sourcemap: false,
    assetsInlineLimit: Number.MAX_SAFE_INTEGER,
    cssCodeSplit: false,
    lib: {
      entry: fileURLToPath(new URL("./src/main.ts", import.meta.url)),
      formats: ["iife"],
      name: "TroupeEditor",
      fileName: () => "editor.js",
      cssFileName: "editor",
    },
  },
});
