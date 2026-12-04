import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { defineConfig } from "vite";
import type { Plugin } from "vite";
import react from "@vitejs/plugin-react";

// The code editor the Files view frames (troupe #1351), carried beside the app under
// `editor/` rather than in its bundle: the window frames it from the app's own origin,
// sandboxed and granted nothing, where a session's files are edited without the plane's
// artifacts host. Built by `@troupe/editor` (this package's `build` builds it first); the
// development server serves the same files at the same path.
const EDITOR_FILES = ["index.html", "editor.js", "editor.css"];
const editorDist = fileURLToPath(new URL("../editor/dist/", import.meta.url));
const TYPES: Record<string, string> = { html: "text/html; charset=utf-8", js: "text/javascript; charset=utf-8", css: "text/css; charset=utf-8" };

function editorFrame(): Plugin {
  return {
    name: "troupe-editor-frame",
    configureServer(server) {
      server.middlewares.use("/editor/", (req, res) => {
        const name = (req.url ?? "/").split("?")[0]!.replace(/^\//, "") || "index.html";
        if (!EDITOR_FILES.includes(name) || !existsSync(`${editorDist}${name}`)) {
          res.statusCode = 404;
          res.end(EDITOR_FILES.includes(name) ? "The editor is not built: pnpm --filter @troupe/editor build\n" : "Not found\n");
          return;
        }
        res.setHeader("content-type", TYPES[name.split(".").pop() ?? ""] ?? "application/octet-stream");
        res.end(readFileSync(`${editorDist}${name}`));
      });
    },
    generateBundle() {
      for (const name of EDITOR_FILES) {
        const path = `${editorDist}${name}`;
        if (!existsSync(path)) this.error(`The editor is not built (${path}): pnpm --filter @troupe/editor build`);
        this.emitFile({ type: "asset", fileName: `editor/${name}`, source: readFileSync(path) });
      }
    },
  };
}

// The release, for the launcher's footer and the service worker. pnpm sets it for every
// script it runs; anything else building this is a development build.
const version = process.env["npm_package_version"] ?? "dev";

// The service worker (`public/sw.js`) names its app-shell cache by the release, so a new
// release's worker drops the last one's cache as it takes over (troupe #1420). The worker is
// a plain file beside the bundle, which the bundler does not read, so the release is written
// over its token in the copy the build puts out and in what the development server serves.
const WORKER_TOKEN = "__TROUPE_VERSION__";
const workerSource = fileURLToPath(new URL("./public/sw.js", import.meta.url));

function workerRelease(base: string): Plugin {
  const stamped = (): string => readFileSync(workerSource, "utf8").replaceAll(WORKER_TOKEN, version.replace(/[^\w.+-]/g, "_"));
  let outDir = "";
  return {
    name: "troupe-worker-release",
    configResolved(config) {
      outDir = resolve(config.root, config.build.outDir);
    },
    configureServer(server) {
      server.middlewares.use(`${base}sw.js`, (_req, res) => {
        res.setHeader("content-type", "text/javascript; charset=utf-8");
        res.setHeader("cache-control", "no-cache");
        res.end(stamped());
      });
    },
    writeBundle() {
      writeFileSync(resolve(outDir, "sw.js"), stamped());
    },
  };
}

// A plain web build. The same bundle is what a Tauri or Electron shell would load, so
// nothing here assumes Node APIs in the renderer.
//
// Where the bundle is served from. `/` in development and for a desktop shell, which
// owns its whole origin; a sub-path in a deployment that puts the GUI beside something
// else on one host. Being on the plane's own origin is worth a little config: same
// origin means no CORS allowlist to keep in step, and one fewer thing to get wrong.
// Normalised rather than taken literally, so `app`, `/app` and `/app/` all mean the
// same thing. A leading slash is what a POSIX shell on Windows rewrites into a drive
// path when it is passed to `docker build --build-arg`, and a bundle whose asset URLs
// begin `/Program Files/Git/app/` is a broken image that builds perfectly.
const raw = (process.env["TROUPE_GUI_BASE"] ?? "/").trim();
const base = raw === "" || raw === "/" ? "/" : `/${raw.replace(/^\/+|\/+$/g, "")}/`;

export default defineConfig({
  base,
  plugins: [react(), editorFrame(), workerRelease(base)],
  define: { __TROUPE_VERSION__: JSON.stringify(version) },
  resolve: {
    alias: {
      // The client is resolved to its source, not its `dist`. Without this a change to
      // the protocol client only reaches the running app after a separate build, and
      // what you are looking at is quietly one build behind.
      "@troupe/client": fileURLToPath(new URL("../../packages/client/src/index.ts", import.meta.url)),
    },
  },
  server: { port: 5173, strictPort: true },
  build: { target: "es2022", sourcemap: true },
});
