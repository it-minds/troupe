// Put the code editor's build (`apps/editor/dist`) where the plane serves it from, its
// artifacts host's `/editor/` (`apps/troupe_plane/priv/static/editor` at the repository's
// root), or check that what is there is the build.
//
//   pnpm editor          build the editor and copy it to the plane
//   pnpm editor:check    build the editor and fail if the plane's copy is not that build
//
// The plane's image is built from the Elixir umbrella alone, with no Node in it, so the
// three files are committed beside the plane's other static files, as its theme is, and the
// check (CI) keeps them the build of the editor's source: an editor changed without
// `pnpm editor` fails it, naming the file. The desktop app's own build carries the same
// files under `editor/` for its window, built from the same source.

import { existsSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const FILES = ["index.html", "editor.js", "editor.css"];
const built = fileURLToPath(new URL("../apps/editor/dist/", import.meta.url));
const plane = fileURLToPath(new URL("../../../apps/troupe_plane/priv/static/editor/", import.meta.url));
const check = process.argv.includes("--check");

for (const file of FILES) {
  if (!existsSync(`${built}${file}`)) {
    console.error(`apps/editor/dist/${file} is missing: build the editor first (pnpm --filter @troupe/editor build).`);
    process.exit(1);
  }
}

if (check) {
  const stale = FILES.filter((f) => !existsSync(`${plane}${f}`) || !readFileSync(`${plane}${f}`).equals(readFileSync(`${built}${f}`)));
  const extra = existsSync(plane) ? readdirSync(plane).filter((f) => !FILES.includes(f)) : [];
  if (stale.length > 0 || extra.length > 0) {
    for (const f of stale) console.error(`apps/troupe_plane/priv/static/editor/${f} is not the editor's build.`);
    for (const f of extra) console.error(`apps/troupe_plane/priv/static/editor/${f} is not one of the editor's files.`);
    console.error("Run `pnpm editor` in clients/gui and commit what it writes.");
    process.exit(1);
  }
  console.log(`the plane's editor is the build: ${FILES.join(", ")}`);
} else {
  rmSync(plane, { recursive: true, force: true });
  mkdirSync(plane, { recursive: true });
  for (const f of FILES) writeFileSync(`${plane}${f}`, readFileSync(`${built}${f}`));
  console.log(`copied the editor's build to apps/troupe_plane/priv/static/editor: ${FILES.join(", ")}`);
}
