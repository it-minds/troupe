// Rebuilds the plane's fixture of a built web app artifact from the `web-app-artifact`
// skill's own text, for whoever changes the skill's template.
//
//     node scripts/artifact-template-check.mjs
//
// The skill (apps/troupe_core/priv/skills/web-app-artifact/SKILL.md) gives each file of its
// template under a `### \`path\`` heading followed by one fenced block. This writes those
// files into a directory of its own under the system's temporary directory, adds a font
// (Figtree, the docs' own, OFL) under `src/fonts/` and a `@font-face` for it, so the build
// is a page with two components, a stylesheet and a font file, runs `npm install` and
// `npm run build` there, as an agent would, and puts what `dist/` holds into
// apps/troupe_plane/test/fixtures/web_app_artifact/. The plane's WebAppArtifactTest
// publishes that and asserts the artifacts host blocks none of it, so `mix test` needs no
// Node. Needs node and npm, and the npm registry or a mirror npm is set to.

import { execSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const skill = join(root, "apps/troupe_core/priv/skills/web-app-artifact/SKILL.md");
const font = join(root, "docs/assets/fonts/figtree-latin-400-normal.woff2");
const fixture = join(root, "apps/troupe_plane/test/fixtures/web_app_artifact");

// Each `### \`path\`` heading and the fenced block after it.
function templateFiles(text) {
  const files = new Map();
  const pattern = /^### `([^`]+)`\s*\n+```[^\n]*\n([\s\S]*?)\n```/gm;
  for (const [, path, body] of text.matchAll(pattern)) files.set(path, body + "\n");
  if (!files.has("package.json") || !files.has("build.mjs") || !files.has("index.html")) {
    throw new Error(`${skill} does not give package.json, build.mjs and index.html as files`);
  }
  return files;
}

const work = mkdtempSync(join(tmpdir(), "web-app-artifact-"));
// Fixed commands through the shell, which finds `npm` as `npm.cmd` on Windows too.
const run = (command) => execSync(command, { cwd: work, stdio: "inherit" });

try {
  for (const [path, body] of templateFiles(readFileSync(skill, "utf8"))) {
    mkdirSync(dirname(join(work, path)), { recursive: true });
    writeFileSync(join(work, path), body);
  }

  mkdirSync(join(work, "src/fonts"), { recursive: true });
  copyFileSync(font, join(work, "src/fonts/figtree.woff2"));
  const styles = join(work, "src/styles.css");
  writeFileSync(
    styles,
    '@font-face {\n  font-family: "Figtree";\n  src: url("./fonts/figtree.woff2") format("woff2");\n}\n\n' +
      readFileSync(styles, "utf8").replace("font-family: system-ui", 'font-family: "Figtree", system-ui'),
  );

  run("npm install --no-audit --no-fund");
  run("npm run build");

  rmSync(fixture, { recursive: true, force: true });
  mkdirSync(fixture, { recursive: true });
  const built = readdirSync(join(work, "dist"));
  for (const file of built) copyFileSync(join(work, "dist", file), join(fixture, file));
  console.log(`wrote ${built.join(", ")} to ${fixture}`);
} finally {
  rmSync(work, { recursive: true, force: true });
}
