---
name: web-app-artifact
description: Build a web app with React (several components, styles, fonts, images) in the workspace and publish it as an artifact of static files. Read before writing an interactive page that is more than one HTML file.
requires: [node, npm]
---
A web app is built here, in the workspace, and published as the files the build writes.
The artifacts host serves those files and nothing else: no bundler runs in the browser, no
package is fetched by name when the page opens, and nothing runs on a server behind it.

## The fixed set

`react`, `react-dom` and `esbuild`, at the versions below, and nothing else. Do not add a
package: anything outside this set is not installed here and will not load. A `<script>`
or stylesheet from a CDN, an `import` from a URL and a package fetched at run time are all
blocked by the artifacts host. `npm install` takes the three from the npm registry, or the
mirror this installation's npm is set to; on a pod the registry must be one of the hosts
its profile may reach, and when it is not, say so to the person instead of working around
it.

## The project

Write these files into a directory of their own (here `app/`), then add components under
`src/`.

### `package.json`

```json
{
  "name": "web-app-artifact",
  "private": true,
  "type": "module",
  "scripts": {
    "build": "node build.mjs"
  },
  "dependencies": {
    "react": "19.3.1",
    "react-dom": "19.3.1"
  },
  "devDependencies": {
    "esbuild": "0.28.2"
  }
}
```

### `build.mjs`

```js
import { build } from "esbuild";
import { copyFileSync, mkdirSync, rmSync } from "node:fs";

rmSync("dist", { recursive: true, force: true });
mkdirSync("dist");

await build({
  entryPoints: { app: "src/main.jsx" },
  outdir: "dist",
  bundle: true,
  minify: true,
  format: "iife",
  jsx: "automatic",
  define: { "process.env.NODE_ENV": '"production"' },
  loader: {
    ".woff2": "dataurl",
    ".woff": "dataurl",
    ".ttf": "dataurl",
    ".png": "file",
    ".jpg": "file",
    ".svg": "file",
  },
  sourcemap: false,
  logLevel: "info",
});

copyFileSync("index.html", "dist/index.html");
```

### `index.html`

```html
<!doctype html>
<html lang="en">
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <title>App</title>
    <link rel="stylesheet" href="app.css" />
    <script src="app.js" defer></script>
  </head>
  <body>
    <div id="root"></div>
  </body>
</html>
```

### `src/main.jsx`

```jsx
import { createRoot } from "react-dom/client";
import { App } from "./App.jsx";
import "./styles.css";

createRoot(document.getElementById("root")).render(<App />);
```

### `src/App.jsx`

```jsx
import { Counter } from "./Counter.jsx";

export function App() {
  return (
    <main>
      <h1>App</h1>
      <Counter start={0} />
    </main>
  );
}
```

### `src/Counter.jsx`

```jsx
import { useState } from "react";

export function Counter({ start }) {
  const [count, setCount] = useState(start);
  return (
    <button type="button" onClick={() => setCount(count + 1)}>
      Clicked {count} {count === 1 ? "time" : "times"}
    </button>
  );
}
```

### `src/styles.css`

```css
body {
  font-family: system-ui, sans-serif;
  margin: 2rem;
}
```

## Build and publish

In `app/`: `npm install`, then `npm run build`. The build writes `dist/index.html`,
`dist/app.js`, `dist/app.css` and any image a component or stylesheet imports. Publish them
with `publish_artifact`, kind `html`, naming every file in `dist/`; they keep their paths
below `dist/`, so the page opens `index.html`. Read the answer: anything it names as
blocked will not load, so fix the source, build again and publish a new version.

## What these settings are for

- **One classic script, no module.** The page belongs to no site, so a module script
  (`type="module"`), a `modulepreload` and anything marked `crossorigin` fail even for its
  own files. esbuild writes one `iife` file loaded with `<script src defer>`.
- **Relative paths.** The page is served below the artifact's own address; `app.js`, never
  `/app.js` or `/assets/...`.
- **No inline script.** Keep every script in `src/`; no `<script>` body and no `onclick=`
  in `index.html`. React's `onClick` is fine.
- **Styles and fonts as files.** Import a stylesheet from a component and it is bundled
  into `app.css`. Put a font file under `src/` and point at it from the CSS
  (`src: url("./fonts/body.woff2")`): the build writes it into `app.css` as a `data:`
  address, the only way the page can load a font. Images are written beside `app.js`.
- **No source maps.** A map would be one more file nobody reads.

## What the page cannot do

- Read a file with `fetch`, `XMLHttpRequest`, `EventSource` or `import()`, even its own,
  or reach any server but its shared state below. Import data instead: `import rows from "./data.json"` is bundled
  into `app.js`.
- Keep anything in the browser: `localStorage`, `sessionStorage` and cookies throw. Hold
  state in memory, and what must last in the shared state below.
- Change its address with the history API: use `#` routes if it has pages.

## Keeping state

The page keeps one shared state document on the plane: a JSON value of at most 256 KiB.
Everyone who may read the artifact reads the same document, and anyone of them saves over it;
it is not per person, and it is not for secrets. Load the host's script in `index.html`,
before `app.js`, with `<script src="/_bridge.js"></script>` (that one absolute path is
allowed), and use its three calls:

- `await troupe.state.get()` answers `{document, version, updated_by}`; `document` is `null`
  and `version` `0` before the first save.
- `await troupe.state.put(document, version)` saves over the `version` read and answers the
  new row. If somebody saved since, it rejects with an error whose `code` is
  `"version_mismatch"` and whose `current` is the row as it is now: merge the person's change
  into `current.document` and save again with `current.version`.
- `troupe.state.onChange((row) => ...)` is called when somebody else's save is seen, at the
  latest when the page's window comes back into focus.

You read the state on your next run from `.troupe/artifacts/<artifact id>/state.json` in the
workspace, or now with the `artifact_state` tool, which saves it under the same rule. A new
version of the artifact keeps the state.
