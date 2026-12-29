// A session's instructions as layers (troupe #55): `context.get`'s files in the order the
// prompt reads them, each memory document named with its version and where it came from,
// each file with its path, and a file found and not read still listed, saying why.

import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { instructionLayers } from "../src/index.js";
import type { InstructionsContext } from "../src/index.js";

const file = (scope: string, path: string, extra: Record<string, unknown> = {}) => ({
  scope,
  path,
  size: 10,
  chars: 10,
  budget: 16000,
  status: "whole",
  hash: "sha256:0123456789abcdef",
  ...extra,
});

describe("instructionLayers", () => {
  it("says which layer each skill read came from, and nothing for one it is not told", () => {
    const skills = [{ name: "house-style", calls: 2 }, { name: "deploy", calls: 1 }, { name: "old", calls: 1 }];
    const sources = [{ name: "house-style", from: "organisation" }, { name: "deploy", from: "yours" }];
    const rows = instructionLayers({ budget: 16000, used: 0, files: [], skills: sources }, { skills });
    assert.equal(rows.at(-1)?.what, "house-style, read 2 times (the organisation); deploy, read once (yours); old, read once");
  });

  it("lists every layer in order: the agent, organisation, team, profile, yours, the repository's, the project's, the skills read", () => {
    const context: InstructionsContext = {
      budget: 16000,
      used: 40,
      memory_from: { source: "https://plane.example.test", fetched_at: "2026-10-23T09:00:00Z" },
      files: [
        file("organisation", "memory:organisation", { version: 3, label: "the organisation's memory", budget: 8192 }),
        file("team", "memory:team/design", { version: 5, name: "design", label: "the team design's memory", budget: 8192 }),
        file("profile", "memory:profile/dev", { version: 1, name: "dev", label: "the profile dev's memory", budget: 8192 }),
        file("user", "/home/me/.config/troupe/AGENTS.md"),
        file("root", "/home/me/project/AGENTS.md"),
        file("root", "/home/me/project/CLAUDE.md", { status: "skipped", reason: "not read: run troupe onboard", hash: null }),
        file("brief", "/home/me/project/.troupe/memory.md", { status: "absent", hash: null }),
      ],
    };

    const rows = instructionLayers(context, { agent: "build", skills: [{ name: "release-notes", calls: 2 }, { name: "deploy", calls: 1 }] });

    assert.deepEqual(
      rows.map((r) => [r.heading, r.what, r.version, r.read]),
      [
        ["Agent", "build", "", "at session start"],
        ["Organisation", "the organisation's memory", "version 3", "next turn"],
        ["Team", "the team design's memory", "version 5", "next turn"],
        ["Profile", "the profile dev's memory", "version 1", "next turn"],
        ["Yours", "AGENTS.md", "01234567", "next turn"],
        ["Repository", "AGENTS.md", "01234567", "next turn"],
        ["Repository", "CLAUDE.md", "", "next turn"],
        ["Project", ".troupe/memory.md", "", "next turn"],
        ["Skills read", "release-notes, read 2 times; deploy, read once", "", "when an agent asks for it"],
      ],
    );

    // A file is written short of its directory, its whole path kept for its title.
    assert.deepEqual(
      rows.map((r) => r.path),
      [null, null, null, null, "/home/me/.config/troupe/AGENTS.md", "/home/me/project/AGENTS.md", "/home/me/project/CLAUDE.md", "/home/me/project/.troupe/memory.md", null],
    );
    assert.equal(rows[0]?.note, "its definition");
    assert.equal(rows[1]?.source, "https://plane.example.test, fetched 2026-10-23T09:00:00Z");
    assert.equal(rows[4]?.source, "your config directory, on this machine");
    assert.deepEqual(
      rows.map((r) => r.inForce),
      [true, true, true, true, true, true, false, false, true],
    );
    assert.equal(rows[6]?.note, "not read: run troupe onboard");
    assert.equal(rows[7]?.note, "absent");
  });

  it("says the project's file whole or trimmed, the agent unnamed, and no skill read yet", () => {
    const rows = instructionLayers({
      budget: 16000,
      used: 10,
      files: [file("brief", "C:\\work\\project\\.troupe\\memory.md", { status: "trimmed", trimmed: 40 })],
    });
    assert.deepEqual(
      rows.map((r) => [r.heading, r.what, r.note]),
      [
        ["Agent", "the session's agent", "its definition"],
        ["Project", ".troupe\\memory.md", "trimmed: 40 characters cut"],
        ["Skills read", "none yet", ""],
      ],
    );
    const whole = instructionLayers({ budget: 16000, used: 10, files: [file("brief", "/p/.troupe/memory.md")] });
    assert.equal(whole[1]?.note, "whole");
  });

  it("names a pod's memory as the session's, as the pod says it", () => {
    const rows = instructionLayers({
      budget: 16000,
      used: 0,
      memory_from: { source: "the plane, when the session started", fetched_at: null },
      files: [file("profile", "memory:profile/fixing", { version: 2, label: "the profile fixing's memory" })],
    });

    assert.equal(rows[1]?.source, "the plane, when the session started");
    assert.equal(rows[1]?.heading, "Profile");
    assert.equal(rows[1]?.what, "the profile fixing's memory");
  });

  // #55's user level: the person's own memory from the plane, after the organisation's,
  // before their own file, named as theirs with its version.
  it("lists the person's own memory after the organisation's and before their own file", () => {
    const rows = instructionLayers({
      budget: 16000,
      used: 10,
      memory_from: { source: "https://plane.example.test", fetched_at: "2026-10-25T09:00:00Z" },
      files: [
        file("organisation", "memory:organisation", { version: 3, label: "the organisation's memory" }),
        file("person", "memory:user", { version: 2, label: "your own memory" }),
        file("user", "/home/me/.config/troupe/AGENTS.md"),
      ],
    });

    assert.deepEqual(
      rows.slice(1, -1).map((r) => [r.layer, r.heading, r.what, r.version]),
      [
        ["organisation", "Organisation", "the organisation's memory", "version 3"],
        ["person", "Yours", "your own memory", "version 2"],
        ["yours", "Yours", "AGENTS.md", "01234567"],
      ],
    );
    assert.equal(rows[2]?.source, "https://plane.example.test, fetched 2026-10-25T09:00:00Z");
  });
});
