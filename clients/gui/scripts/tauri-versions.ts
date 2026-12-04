// Fail when an npm package of Tauri and its crate are on different minors.
//
//   pnpm tauri:check
//
// `tauri build` refuses an npm package and a crate that differ in their minor ("Found
// version mismatched Tauri packages"): `@tauri-apps/api` against the `tauri` crate, and
// each `@tauri-apps/plugin-<name>` against `tauri-plugin-<name>`. A lockfile refresh can
// move one half alone, and the only thing that said so was a native build, a quarter of
// an hour into the pull request into `main`. This reads the two lockfiles, which is all it
// needs, so it runs with the GUI's light checks, on a Dependabot pull request's own run.
//
// The versions compared are the ones the lockfiles resolve, not the ranges the manifests
// ask for. A package with no crate, or a crate named by no package, is not a pair and is
// left alone, except a plugin's package with no crate, which cannot build and is reported.

import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const pnpmLock = join(here, "..", "pnpm-lock.yaml");
const cargoLock = join(here, "..", "apps", "desktop", "src-tauri", "Cargo.lock");

const minor = (version: string): string => version.split(".").slice(0, 2).join(".");

function add(found: Map<string, string[]>, name: string, version: string): void {
  found.set(name, [...(found.get(name) ?? []), version]);
}

// `'@tauri-apps/plugin-http@2.9.0':` lines of the lockfile's `packages` section.
export function npmVersions(text: string): Map<string, string[]> {
  const found = new Map<string, string[]>();
  for (const m of text.matchAll(/^ {2}'?(@tauri-apps\/(?:api|plugin-[a-z0-9-]+))@(\d+\.\d+\.\d+)'?:\s*$/gm)) {
    add(found, m[1] ?? "", m[2] ?? "");
  }
  return found;
}

// `name = "tauri-plugin-http"` then `version = "2.9.0"` in a `[[package]]` of Cargo.lock.
export function crateVersions(text: string): Map<string, string[]> {
  const found = new Map<string, string[]>();
  for (const m of text.matchAll(/^name = "(tauri|tauri-plugin-[a-z0-9-]+)"\nversion = "(\d+\.\d+\.\d+)"/gm)) {
    add(found, m[1] ?? "", m[2] ?? "");
  }
  return found;
}

export function mismatches(npm: Map<string, string[]>, crates: Map<string, string[]>): string[] {
  const problems: string[] = [];
  for (const [pkg, npmFound] of npm) {
    const crate = pkg === "@tauri-apps/api" ? "tauri" : pkg.replace("@tauri-apps/plugin-", "tauri-plugin-");
    const crateFound = crates.get(crate);
    if (!crateFound) {
      problems.push(`${pkg} ${npmFound.join(", ")} has no crate ${crate} in Cargo.lock`);
      continue;
    }
    const minors = new Set([...npmFound, ...crateFound].map(minor));
    if (minors.size > 1) {
      problems.push(`${pkg} ${npmFound.join(", ")} (pnpm-lock.yaml) and ${crate} ${crateFound.join(", ")} (Cargo.lock) are not the same minor`);
    }
  }
  return problems;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const problems = mismatches(npmVersions(readFileSync(pnpmLock, "utf8")), crateVersions(readFileSync(cargoLock, "utf8")));
  if (problems.length > 0) {
    console.error("Tauri's npm packages and crates are on different minors, and `tauri build` refuses that:");
    for (const p of problems) console.error(`  ${p}`);
    console.error("Hold the package to the crate's minor in apps/desktop/package.json, or move the crate with it.");
    process.exit(1);
  }
  console.log("Tauri's npm packages and crates are on the same minors.");
}
