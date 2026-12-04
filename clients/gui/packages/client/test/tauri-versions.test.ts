// The check that Tauri's npm packages and crates are on the same minors
// (scripts/tauri-versions.ts): the pairing it makes, what it names when a lockfile moved one
// half alone, and the repository's own two lockfiles, which agree.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, it } from "node:test";
import { crateVersions, mismatches, npmVersions } from "../../../scripts/tauri-versions.js";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..", "..", "..");

const pnpmLock = (api: string, http: string) => `packages:

  '@tauri-apps/api@${api}':
    resolution: {integrity: sha512-x}
    engines: {node: '>= 10'}

  '@tauri-apps/cli@2.13.0':
    resolution: {integrity: sha512-y}

  '@tauri-apps/plugin-http@${http}':
    resolution: {integrity: sha512-z}
`;

const cargoLock = (tauri: string, http: string) => `[[package]]
name = "tauri"
version = "${tauri}"
dependencies = ["x"]

[[package]]
name = "tauri-plugin-http"
version = "${http}"

[[package]]
name = "tauri-plugin-deep-link"
version = "2.6.3"
`;

describe("tauri-versions", () => {
  it("passes where each package is on its crate's minor, whatever the patch", () => {
    const npm = npmVersions(pnpmLock("2.12.4", "2.9.1"));
    const crates = crateVersions(cargoLock("2.12.2", "2.9.0"));
    assert.deepEqual(mismatches(npm, crates), []);
  });

  it("names @tauri-apps/api against tauri when the package moved a minor ahead", () => {
    const problems = mismatches(npmVersions(pnpmLock("2.13.0", "2.9.0")), crateVersions(cargoLock("2.12.2", "2.9.0")));
    assert.equal(problems.length, 1);
    assert.match(problems[0] ?? "", /@tauri-apps\/api 2\.13\.0 .* tauri 2\.12\.2/);
  });

  it("names a plugin's package against its crate, and a package that has no crate", () => {
    const problems = mismatches(npmVersions(pnpmLock("2.12.4", "2.10.0")), crateVersions(cargoLock("2.12.2", "2.9.0")));
    assert.equal(problems.length, 1);
    assert.match(problems[0] ?? "", /plugin-http 2\.10\.0 .* tauri-plugin-http 2\.9\.0/);

    const none = mismatches(npmVersions(pnpmLock("2.12.4", "2.9.0")), crateVersions("[[package]]\nname = \"tauri\"\nversion = \"2.12.2\"\n"));
    assert.match(none[0] ?? "", /no crate tauri-plugin-http/);
  });

  it("holds for the repository's own lockfiles", () => {
    const npm = npmVersions(readFileSync(resolve(root, "pnpm-lock.yaml"), "utf8"));
    assert.ok(npm.has("@tauri-apps/api"));
    const run = spawnSync("pnpm", ["tauri:check"], { cwd: root, encoding: "utf8", shell: process.platform === "win32" });
    assert.equal(run.status, 0, run.stdout + run.stderr);
  });
});
